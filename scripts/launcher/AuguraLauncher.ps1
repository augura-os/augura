[CmdletBinding()]
param(
    [string]$ProjectRoot = '',
    [switch]$SmokeTest,
    [string]$SmokePath,
    [switch]$Resume
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Management.Automation
Import-Module (Join-Path $PSScriptRoot 'LauncherCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../local-backup/Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../setup/SetupCommon.psm1') -Force
$script:ProjectRootExplicit = [bool]$ProjectRoot
if (-not $ProjectRoot) {
    $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
}

$script:Busy = $false
$script:PowerShell = $null
$script:AsyncResult = $null
$script:OperationCompletion = $null
$script:RecentError = ''
$script:RestorePath = $null
$script:RestorePassword = $null
$script:OperationButtons = @()
$script:SetupStatePath = Join-Path $HOME 'AuguraLauncher/setup-state.json'
$script:ResumeSetup = $Resume.IsPresent
$script:SetupInProgress = $false

function New-Label {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width, [int]$Height, [float]$Size = 10, [bool]$Bold = $false)
    $label = [System.Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.Location = [System.Drawing.Point]::new($X, $Y)
    $label.Size = [System.Drawing.Size]::new($Width, $Height)
    $label.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', $Size, $(if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }))
    return $label
}

function New-LauncherButton {
    param([string]$Text, [int]$X, [int]$Y, [int]$Width = 170)
    $button = [System.Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.Location = [System.Drawing.Point]::new($X, $Y)
    $button.Size = [System.Drawing.Size]::new($Width, 42)
    $button.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 10)
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.FlatAppearance.BorderSize = 0
    $button.BackColor = [System.Drawing.Color]::White
    $button.ForeColor = [System.Drawing.Color]::FromArgb(38, 38, 36)
    $button.UseVisualStyleBackColor = $false
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(235, 235, 232)
    $button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(224, 224, 220)
    return $button
}

function New-CardPanel {
    param([int]$X, [int]$Y, [int]$Width, [int]$Height)
    $panel = [System.Windows.Forms.Panel]::new()
    $panel.Location = [System.Drawing.Point]::new($X, $Y)
    $panel.Size = [System.Drawing.Size]::new($Width, $Height)
    $panel.BackColor = [System.Drawing.Color]::White
    return $panel
}

function Set-OperationBusy {
    param([bool]$Busy, [string]$Operation = '')
    $script:Busy = $Busy
    foreach ($button in $script:OperationButtons) {
        $button.Enabled = -not $Busy
    }
    if ($Busy) {
        $script:DetailLabel.Text = $Operation
    }
}

function Start-ScriptOperation {
    param(
        [string]$Name,
        [string]$ScriptPath,
        [hashtable]$Parameters,
        [scriptblock]$Completion
    )
    if ($script:Busy) {
        [void][System.Windows.Forms.MessageBox]::Show($form, '另一项操作正在进行，请等待完成。', '请稍候')
        return
    }
    $runspace = $null
    try {
        $script:RecentError = ''
        [void](Initialize-AuguraDockerPath)
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.Open()
        $script:PowerShell = [System.Management.Automation.PowerShell]::Create()
        $script:PowerShell.Runspace = $runspace
        [void]($script:PowerShell.AddCommand($ScriptPath))
        foreach ($entry in $Parameters.GetEnumerator()) {
            [void]($script:PowerShell.AddParameter([string]$entry.Key, $entry.Value))
        }
        $script:OperationCompletion = $Completion
        $script:AsyncResult = $script:PowerShell.BeginInvoke()
        Set-OperationBusy -Busy $true -Operation $Name
    } catch {
        $script:RecentError = $_.Exception.Message
        if ($script:PowerShell) { $script:PowerShell.Dispose() }
        if ($runspace) { $runspace.Dispose() }
        $script:PowerShell = $null
        $script:AsyncResult = $null
        Set-OperationBusy -Busy $false
        [void][System.Windows.Forms.MessageBox]::Show($form, "无法开始操作：$($_.Exception.Message)", '操作失败')
    }
}

function Get-SetupStageText {
    param([object]$State)

    $elapsed = [DateTime]::UtcNow - [DateTime]::Parse($State.updated_at).ToUniversalTime()
    $elapsedText = '{0:mm\:ss}' -f $elapsed
    $stage = switch ($State.current_step) {
        'preflight' { '正在检查 Windows、虚拟化、磁盘和运行环境。' }
        'awaiting_consent' { '等待你确认安装内容与必要系统授权。' }
        'installing_dependencies' { '正在配置 Docker/WSL。Docker 安装包通常约 600 MB，可能需要系统授权或重启。' }
        'reboot_required' { '系统组件已配置，需要重启后自动继续。' }
        'resuming' { '正在恢复安装状态并继续未完成的步骤。' }
        'downloading_release' { '正在下载固定版本和运行镜像。体量以发行清单为准，可最小化窗口。' }
        'starting_services' { '正在启动本地服务并进行健康检查。' }
        'ready' { 'Augura 已准备就绪。' }
        'needs_attention' { '需要你处理当前问题后才能继续。' }
        default { '安装暂时停止，可重试或导出诊断。' }
    }
    return "$stage`n已进行 $elapsedText"
}

function Start-SetupFlow {
    param(
        [switch]$ResumeSetup,
        [switch]$ConfigureDockerMirrors
    )

    if ($script:Busy) { return }
    if (-not $ResumeSetup) {
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $ubr = Get-WindowsUpdateBuildRevision
            $compatibility = Get-WindowsCompatibility -Caption $os.Caption -Version $os.Version -ProductType $os.ProductType -OSArchitecture $os.OSArchitecture -ProcessorArchitecture $env:PROCESSOR_ARCHITECTURE -Ubr $ubr
            foreach ($warning in $compatibility.Warnings) {
                $answer = [System.Windows.Forms.MessageBox]::Show(
                    $form,
                    "$warning`n`n是否继续安装？",
                    'Windows 兼容性提示',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                )
                if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            }
        } catch {
            $script:RecentError = $_.Exception.Message
        }
    }
    $dockerInstallation = Get-DockerInstallation
    if ($dockerInstallation.DesktopPath) {
        $env:AUGURA_ACCEPT_DOCKER_LICENSE = '0'
    } else {
        $licenseAnswer = [System.Windows.Forms.MessageBox]::Show(
            $form,
            "Augura 需要安装 Docker Desktop 才能继续。点击【是】表示你已阅读并同意 Docker Desktop 订阅服务协议。`n`nDocker 条款：https://www.docker.com/legal/docker-subscription-service-agreement/`n`n是否同意并继续？",
            '确认 Docker 许可',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        if ($licenseAnswer -ne [System.Windows.Forms.DialogResult]::Yes) {
            $env:AUGURA_ACCEPT_DOCKER_LICENSE = '0'
            return
        }
        $env:AUGURA_ACCEPT_DOCKER_LICENSE = '1'
    }
    if (-not $ResumeSetup) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            $form,
            "Augura 将先检查运行环境，再完成本地安装。`n`n如果需要 Docker/WSL，可能出现系统授权、Docker 许可和重启提示。重启后安装向导会自动继续，无需重新运行安装器。`n`n是否开始？",
            '开始使用 Augura',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    $script:SetupInProgress = $true
    Start-ScriptOperation -Name '正在准备 Augura 本地运行环境。' -ScriptPath (Join-Path $PSScriptRoot '../setup/Invoke-Setup.ps1') -Parameters @{
        ProjectRoot = $ProjectRoot
        LauncherPath = $PSCommandPath
        StatePath = $script:SetupStatePath
        ProductVersion = ''
        Resume = $ResumeSetup.IsPresent
        ConfigureDockerMirrors = $ConfigureDockerMirrors.IsPresent
    } -Completion {
        param($Output, $ErrorMessage)
        $script:ResumeSetup = $false
        $script:SetupInProgress = $false
        if ($ErrorMessage) {
            $script:RecentError = $ErrorMessage
            [void][System.Windows.Forms.MessageBox]::Show($form, "安装暂时无法继续：$ErrorMessage`n请重试或导出诊断。", '安装未完成')
            return
        }
        try {
            $state = Read-SetupState -Path $script:SetupStatePath
            if ($state.current_step -eq 'reboot_required') {
                $answer = [System.Windows.Forms.MessageBox]::Show(
                    $form,
                    "系统组件已配置，需要重启电脑才能继续。`n`n选择【是】将立即重启；选择【否】可稍后自行重启。下次登录时安装向导会自动继续。",
                    '需要重启',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                )
                if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
                    Restart-Computer
                }
                return
            }
            if ($state.current_step -eq 'ready') {
                Refresh-LauncherStatus
                $address = ''
                $openError = ''
                try {
                    $address = Get-AuguraWebAddress -ProjectRoot $ProjectRoot
                    Start-Process -FilePath $address
                } catch {
                    $openError = $_.Exception.Message
                }
                if ($state.release_notice -or $openError) {
                    $versionText = if ($state.product_version) { "版本：$($state.product_version)`n" } else { '' }
                    $openText = if ($address -and -not $openError) { "已自动打开操作页面：$address" } else { "安装已完成，但浏览器未能自动打开。请点击【打开 Augura】。$openError" }
                    $noticeText = if ($state.release_notice) { "`n`n$($state.release_notice)" } else { '' }
                    [void][System.Windows.Forms.MessageBox]::Show($form, "$versionText$openText$noticeText", '安装完成')
                }
                return
            }
            $code = if ($state.last_error_code) { $state.last_error_code } else { 'SETUP_FAILED' }
            if ($code -eq 'DOCKER_MIRROR_CONFIRM_REQUIRED') {
                $mirrorAnswer = [System.Windows.Forms.MessageBox]::Show(
                    $form,
                    "多次拉取镜像失败，国内网络拉取 Docker Hub 基础镜像通常需要配置镜像加速器。`n`n是否自动备份并写入 ~/.docker/daemon.json（追加国内镜像源），重启 Docker Desktop 后继续重试？",
                    '配置 Docker 镜像加速',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                )
                if ($mirrorAnswer -eq [System.Windows.Forms.DialogResult]::Yes) {
                    Start-SetupFlow -ResumeSetup -ConfigureDockerMirrors
                }
                return
            }
            if ($code -eq 'UPGRADE_BACKUP_REQUIRED') {
                $fromVer = if ($state.PSObject.Properties.Name -contains 'upgrade_from_version') { [string]$state.upgrade_from_version } else { '' }
                $toVer = if ($state.PSObject.Properties.Name -contains 'upgrade_to_version') { [string]$state.upgrade_to_version } else { '' }
                $summary = if ($fromVer -and $toVer) { "升级（$fromVer -> $toVer）前将先创建全量加密备份。" } else { '升级前将先创建全量加密备份。' }
                $upgradeAnswer = [System.Windows.Forms.MessageBox]::Show(
                    $form,
                    "$summary`n`n点击【是】设置加密密码，完成后将自动执行加密备份并升级到新版。",
                    '升级前加密备份',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                )
                if ($upgradeAnswer -eq [System.Windows.Forms.DialogResult]::Yes) {
                    Show-BackupDialog -ForUpgrade -TargetVersion $toVer -UpgradeSummary $summary
                }
                return
            }
            $details = Protect-LauncherDiagnosticText -Text ([string]$state.last_error_detail)
            $message = Get-SetupUserMessage -Code $code -Details $details
            [void][System.Windows.Forms.MessageBox]::Show($form, "$message`n`n可以从当前步骤重试，无需从头安装。", '安装未完成')
        } catch {
            $script:RecentError = $_.Exception.Message
            [void][System.Windows.Forms.MessageBox]::Show($form, "无法读取安装结果：$($_.Exception.Message)", '安装状态异常')
        }
    }
}

function Start-NativeOperation {
    param([string]$Name, [string]$Action)
    if ($script:Busy) {
        [void][System.Windows.Forms.MessageBox]::Show($form, '另一项操作正在进行，请等待完成。', '请稍候')
        return
    }
    if ($Action -eq 'start') {
        $healthyDeployment = Test-LauncherHealthyDeployment -ProjectRoot $ProjectRoot
        $setupRequired = Test-LauncherSetupRequired -StatePath $script:SetupStatePath -ReleaseVersionPath (Join-Path $ProjectRoot '.release-version') -EnvPath (Join-Path $ProjectRoot '.env') -HealthyDeployment $healthyDeployment
        if ($setupRequired) {
            Start-SetupFlow
            return
        }
    }
    $runspace = $null
    try {
        [void](Initialize-AuguraDockerPath)
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.Open()
        $script:PowerShell = [System.Management.Automation.PowerShell]::Create()
        $script:PowerShell.Runspace = $runspace
        $scriptText = @'
param($Root, $Action, $ModulePath)
Import-Module $ModulePath -Force
if ($Action -eq 'start') {
    [void](Start-AuguraComposeServices -ProjectRoot $Root)
} else {
    Push-Location $Root
    try {
        & docker compose stop
        if ($LASTEXITCODE -ne 0) { throw "Docker Compose stop failed: $LASTEXITCODE" }
    } finally { Pop-Location }
}
'@
        [void]($script:PowerShell.AddScript($scriptText))
        [void]($script:PowerShell.AddParameter('Root', $ProjectRoot))
        [void]($script:PowerShell.AddParameter('Action', $Action))
        [void]($script:PowerShell.AddParameter('ModulePath', (Join-Path $PSScriptRoot 'LauncherCommon.psm1')))
        $script:OperationCompletion = {
            param($Output, $ErrorMessage)
            if ($ErrorMessage) {
                [void][System.Windows.Forms.MessageBox]::Show($form, $ErrorMessage, '操作失败')
            }
            Refresh-LauncherStatus
        }
        $script:AsyncResult = $script:PowerShell.BeginInvoke()
        Set-OperationBusy -Busy $true -Operation $Name
    } catch {
        $script:RecentError = $_.Exception.Message
        if ($script:PowerShell) { $script:PowerShell.Dispose() }
        if ($runspace) { $runspace.Dispose() }
        $script:PowerShell = $null
        $script:AsyncResult = $null
        Set-OperationBusy -Busy $false
        [void][System.Windows.Forms.MessageBox]::Show($form, "无法开始操作：$($_.Exception.Message)", '操作失败')
    }
}

function Show-BackupDialog {
    param(
        [switch]$ForUpgrade,
        [string]$TargetVersion = '',
        [string]$UpgradeSummary = ''
    )
    $dialog = [System.Windows.Forms.Form]::new()
    $dialog.Text = $(if ($ForUpgrade) { '升级前加密备份' } else { '立即备份' })
    $dialog.Size = [System.Drawing.Size]::new(600, 390)
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    [void]($dialog.Controls.Add((New-Label '备份位置' 24 24 120 28)))
    $path = [System.Windows.Forms.TextBox]::new()
    $path.Location = [System.Drawing.Point]::new(150, 24)
    $path.Size = [System.Drawing.Size]::new(300, 30)
    $path.Text = $script:BackupRoot
    [void]($dialog.Controls.Add($path))
    $browse = New-LauncherButton '选择位置' 465 20 95
    $browse.Add_Click({
        $folder = [System.Windows.Forms.FolderBrowserDialog]::new()
        if ($folder.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $path.Text = $folder.SelectedPath
        }
    })
    [void]($dialog.Controls.Add($browse))
    [void]($dialog.Controls.Add((New-Label '加密密码' 24 85 120 28)))
    $password = [System.Windows.Forms.TextBox]::new()
    $password.Location = [System.Drawing.Point]::new(150, 82)
    $password.Size = [System.Drawing.Size]::new(300, 30)
    $password.UseSystemPasswordChar = $true
    [void]($dialog.Controls.Add($password))
    [void]($dialog.Controls.Add((New-Label '确认密码' 24 138 120 28)))
    $confirm = [System.Windows.Forms.TextBox]::new()
    $confirm.Location = [System.Drawing.Point]::new(150, 135)
    $confirm.Size = [System.Drawing.Size]::new(300, 30)
    $confirm.UseSystemPasswordChar = $true
    [void]($dialog.Controls.Add($confirm))
    $warning = New-Label (Get-BackupLocationWarning -ProjectRoot $ProjectRoot -BackupRoot $script:BackupRoot) 24 190 540 52 9
    $path.Add_TextChanged({
        $warning.Text = Get-BackupLocationWarning -ProjectRoot $ProjectRoot -BackupRoot $path.Text
    })
    [void]($dialog.Controls.Add($warning))
    $noteText = if ($ForUpgrade -and $UpgradeSummary) { "$UpgradeSummary 密码遗失将无法恢复。" } else { '备份会短暂停止服务；密码遗失将无法恢复。' }
    [void]($dialog.Controls.Add((New-Label $noteText 24 240 540 30 9)))
    $ok = New-LauncherButton $(if ($ForUpgrade) { '备份并升级' } else { '开始备份' }) 390 300 170
    $ok.Add_Click({
        if ($password.Text -ne $confirm.Text -or -not $password.Text) {
            [void][System.Windows.Forms.MessageBox]::Show('两次输入的密码不一致或为空。')
            return
        }
        if (-not $path.Text.Trim()) {
            [void][System.Windows.Forms.MessageBox]::Show('请选择备份位置。')
            return
        }
        $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dialog.Close()
    })
    [void]($dialog.Controls.Add($ok))
    $result = $dialog.ShowDialog()
    if ($result -ne [System.Windows.Forms.DialogResult]::OK) {
        return
    }
    $secure = ConvertTo-SecureString $password.Text -AsPlainText -Force
    $script:BackupRoot = $path.Text.Trim()
    Write-LauncherConfig -Path $script:ConfigPath -ProjectRoot $ProjectRoot -BackupRoot $script:BackupRoot
    if ($ForUpgrade) {
        $upgradeParams = @{
            ProjectRoot = $ProjectRoot
            BackupRoot = $script:BackupRoot
            Password = $secure
        }
        if ($TargetVersion) { $upgradeParams.TargetVersion = $TargetVersion }
        Start-ScriptOperation -Name '正在执行升级前加密备份并升级到新版，请勿关闭电脑。' -ScriptPath (Join-Path $PSScriptRoot '../upgrade-local.ps1') -Parameters $upgradeParams -Completion {
            param($Output, $ErrorMessage)
            if ($ErrorMessage) {
                [void][System.Windows.Forms.MessageBox]::Show("升级未完成：$ErrorMessage`n若已生成安全备份，请查看日志后重试。", '升级失败')
            } else {
                $archive = ($Output | Where-Object { $_ -match '\.7z$' } | Select-Object -Last 1)
                $backupNote = if ($archive) { "`n安全备份：$archive" } else { '' }
                [void][System.Windows.Forms.MessageBox]::Show("升级已完成，服务健康检查通过。$backupNote", '升级成功')
            }
            Refresh-LauncherStatus
        }
        return
    }
    Start-ScriptOperation -Name '正在创建加密备份，请勿关闭电脑。' -ScriptPath (Join-Path $PSScriptRoot '../local-backup/Backup.ps1') -Parameters @{
        ProjectRoot = $ProjectRoot
        BackupRoot = $script:BackupRoot
        Password = $secure
    } -Completion {
        param($Output, $ErrorMessage)
        if ($ErrorMessage) {
            [void][System.Windows.Forms.MessageBox]::Show("备份失败：$ErrorMessage`n请检查任务状态、空间和备份位置。", '备份失败')
        } else {
            $archive = ($Output | Where-Object { $_ -match '\.7z$' } | Select-Object -Last 1)
            [void][System.Windows.Forms.MessageBox]::Show("备份已完成：`n$archive", '备份成功')
        }
        Refresh-LauncherStatus
    }
}

function Show-RestorePasswordDialog {
    $dialog = [System.Windows.Forms.Form]::new()
    $dialog.Text = '恢复备份'
    $dialog.Size = [System.Drawing.Size]::new(480, 210)
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    [void]($dialog.Controls.Add((New-Label '备份加密密码' 24 30 150 28)))
    $password = [System.Windows.Forms.TextBox]::new()
    $password.Location = [System.Drawing.Point]::new(160, 30)
    $password.Size = [System.Drawing.Size]::new(260, 30)
    $password.UseSystemPasswordChar = $true
    [void]($dialog.Controls.Add($password))
    $ok = New-LauncherButton '验证备份' 250 105 170
    $ok.Add_Click({
        if (-not $password.Text) {
            [void][System.Windows.Forms.MessageBox]::Show('请输入备份密码。')
            return
        }
        $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dialog.Close()
    })
    [void]($dialog.Controls.Add($ok))
    if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
        return $null
    }
    return ConvertTo-SecureString $password.Text -AsPlainText -Force
}

function Start-RestoreOperation {
    param([switch]$SkipSafetyBackup)
    $script:RestoreSkipSafetyBackup = $SkipSafetyBackup.IsPresent
    $operationName = if ($SkipSafetyBackup) {
        '正在按灾难恢复模式还原数据；你已确认跳过当前数据安全备份。'
    } else {
        '正在恢复数据；系统会先创建当前数据的安全备份。'
    }
    Start-ScriptOperation -Name $operationName -ScriptPath (Join-Path $PSScriptRoot '../local-backup/Restore.ps1') -Parameters @{
        ArchivePath = $script:RestorePath
        ProjectRoot = $ProjectRoot
        Password = $script:RestorePassword
        ConfirmRestore = $true
        SkipSafetyBackup = $script:RestoreSkipSafetyBackup
    } -Completion {
        param($RestoreOutput, $RestoreError)
        if ($RestoreError -and -not $script:RestoreSkipSafetyBackup -and $RestoreError -match 'SAFETY_BACKUP_FAILED') {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                $form,
                "无法创建当前数据的安全备份。只有在当前数据已损坏、且你确认不再保留当前数据时，才应跳过安全备份继续恢复。`n`n是否确认以灾难恢复模式继续？",
                '需要灾难恢复确认',
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning
            )
            if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
                Start-RestoreOperation -SkipSafetyBackup
                return
            }
        } elseif ($RestoreError) {
            [void][System.Windows.Forms.MessageBox]::Show("恢复失败：$RestoreError`n请导出诊断并检查安全备份提示。", '恢复失败')
        } else {
            [void][System.Windows.Forms.MessageBox]::Show('恢复已完成，服务健康检查通过。', '恢复成功')
        }
        Refresh-LauncherStatus
    }
}

function Start-RestoreFlow {
    if ($script:Busy) {
        [void][System.Windows.Forms.MessageBox]::Show($form, '另一项操作正在进行，请等待完成。', '请稍候')
        return
    }
    $picker = [System.Windows.Forms.OpenFileDialog]::new()
    $picker.Filter = 'Augura 加密备份 (*.7z)|*.7z'
    $picker.Title = '选择备份包'
    if ($picker.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
        return
    }
    $script:RestorePath = $picker.FileName
    $script:RestorePassword = Show-RestorePasswordDialog
    if ($null -eq $script:RestorePassword) {
        return
    }
    Start-ScriptOperation -Name '正在验证备份并读取版本信息。' -ScriptPath (Join-Path $PSScriptRoot '../local-backup/Inspect.ps1') -Parameters @{
        ArchivePath = $script:RestorePath
        Password = $script:RestorePassword
    } -Completion {
        param($Output, $ErrorMessage)
        if ($ErrorMessage) {
            [void][System.Windows.Forms.MessageBox]::Show("备份验证失败：$ErrorMessage", '无法恢复')
            return
        }
        try {
            $json = ($Output | Select-Object -Last 1)
            $info = $json | ConvertFrom-Json
            $message = "备份时间：$($info.created_at)`n产品版本：$($info.app_version)`n内容：PostgreSQL、Neo4j、MinIO、上传文件、裁决和配置`n`n恢复会覆盖当前数据，并先创建当前数据的安全备份。是否继续？"
            Set-OperationBusy -Busy $true -Operation '请确认恢复范围；确认前不会修改数据。'
            $answer = [System.Windows.Forms.MessageBox]::Show($form, $message, '确认恢复', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                Set-OperationBusy -Busy $false
                return
            }
            Set-OperationBusy -Busy $false
            Start-RestoreOperation
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show("无法读取备份信息：$($_.Exception.Message)", '恢复失败')
        }
    }
}

function Refresh-LauncherStatus {
    if ($script:Busy -or $SmokeTest) {
        return
    }
    try {
        $healthyDeployment = Test-LauncherHealthyDeployment -ProjectRoot $ProjectRoot
        $setupRequired = Test-LauncherSetupRequired -StatePath $script:SetupStatePath -ReleaseVersionPath (Join-Path $ProjectRoot '.release-version') -EnvPath (Join-Path $ProjectRoot '.env') -HealthyDeployment $healthyDeployment
        if ($setupRequired) {
            $script:StateDot.ForeColor = [System.Drawing.Color]::FromArgb(181, 93, 44)
            $script:StateLabel.ForeColor = [System.Drawing.Color]::FromArgb(181, 93, 44)
            $script:StateLabel.Text = '需要处理'
            $script:DetailLabel.Text = '本地运行环境尚未完成，请点击【继续安装】。'
            $startButton.Text = '继续安装'
            return
        }
        $startButton.Text = '启动服务'
        [void](Initialize-AuguraDockerPath)
        [void](Invoke-NativeCommand -FilePath 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}'))
        $running = @(Get-RunningServices -ProjectRoot $ProjectRoot)
        $servicesRunning = $running.Count -gt 0
        $apiReady = ($running -contains 'api') -and ($running -contains 'web') -and (Test-AuguraEndpointsHealthy -ProjectRoot $ProjectRoot)
        $activeJobs = 0
        if ($running -contains 'postgres') {
            try { $activeJobs = Get-ActiveAnalysisJobCount -ProjectRoot $ProjectRoot } catch { $activeJobs = 0 }
        }
        $latest = Get-LatestBackupStatus -BackupRoot $script:BackupRoot
        $locationWarning = Get-BackupLocationWarning -ProjectRoot $ProjectRoot -BackupRoot $script:BackupRoot
        $needsAttention = [bool]($latest.Warning -or $locationWarning)
        $state = Get-LauncherState -DockerAvailable $true -ServicesRunning $servicesRunning -ApiReady $apiReady -NeedsAttention $needsAttention -ActiveJobs $activeJobs
        $stateColor = switch ($state.Code) {
            'ready' { [System.Drawing.Color]::FromArgb(42, 125, 91) }
            'starting' { [System.Drawing.Color]::FromArgb(155, 111, 35) }
            'action' { [System.Drawing.Color]::FromArgb(181, 93, 44) }
            default { [System.Drawing.Color]::FromArgb(176, 68, 62) }
        }
        $script:StateDot.ForeColor = $stateColor
        $script:StateLabel.ForeColor = $stateColor
        $script:StateLabel.Text = $state.Text
        $script:DetailLabel.Text = $state.Detail
        $script:BackupLabel.Text = $latest.Text
        $script:BackupWarningLabel.Text = (@($latest.Warning, $locationWarning) | Where-Object { $_ }) -join ' '
    } catch {
        $script:StateDot.ForeColor = [System.Drawing.Color]::FromArgb(176, 68, 62)
        $script:StateLabel.ForeColor = [System.Drawing.Color]::FromArgb(176, 68, 62)
        $script:StateLabel.Text = '异常'
        $script:DetailLabel.Text = '服务无法启动，请检查 Docker 或导出诊断。'
        $script:RecentError = $_.Exception.Message
    }
}

$script:BackupRoot = Join-Path $HOME 'AuguraBackups'
$script:ConfigPath = Join-Path $HOME 'AuguraLauncher/config.json'
$config = Read-LauncherConfig -Path $script:ConfigPath
if ($config.ContainsKey('backup_root')) {
    $script:BackupRoot = $config.backup_root
}
if (-not $script:ProjectRootExplicit) {
    $rootCandidate = if ($config.ContainsKey('project_root')) { $config.project_root } else { $ProjectRoot }
    $ProjectRoot = Resolve-LauncherProjectRoot -CurrentRoot $rootCandidate
    if ($ProjectRoot -ne $rootCandidate) {
        Write-LauncherConfig -Path $script:ConfigPath -ProjectRoot $ProjectRoot -BackupRoot $script:BackupRoot
    }
}

$form = [System.Windows.Forms.Form]::new()
$form.Text = 'Augura Launcher'
$form.Size = [System.Drawing.Size]::new(760, 680)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.MinimizeBox = $true
$form.BackColor = [System.Drawing.Color]::FromArgb(247, 247, 245)
$form.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', 10)
$form.Add_FormClosing({
    param($Sender, $Event)
    if ($script:Busy) {
        $Event.Cancel = $true
        [void][System.Windows.Forms.MessageBox]::Show($form, '备份或恢复正在进行。为避免服务停在中途，请等待操作完成后再关闭。', '操作进行中')
    }
})

[void]($form.Controls.Add((New-Label 'Augura' 32 20 420 44 24 $true)))
$subtitle = New-Label '本地创意智能工作台' 34 66 430 28 10
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(110, 110, 104)
[void]($form.Controls.Add($subtitle))
$badge = New-CardPanel 596 30 112 34
$badge.BackColor = [System.Drawing.Color]::FromArgb(236, 236, 232)
$badgeLabel = New-Label '本地运行' 0 5 112 24 9
$badgeLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$badgeLabel.ForeColor = [System.Drawing.Color]::FromArgb(91, 91, 85)
[void]($badge.Controls.Add($badgeLabel))
[void]($form.Controls.Add($badge))

$statusCard = New-CardPanel 32 112 676 156
[void]($statusCard.Controls.Add((New-Label '运行状态' 22 14 200 24 9)))
$script:StateDot = New-Label '●' 22 49 24 28 14 $true
$script:StateDot.ForeColor = [System.Drawing.Color]::FromArgb(42, 125, 91)
[void]($statusCard.Controls.Add($script:StateDot))
$script:StateLabel = New-Label '启动中' 52 48 170 32 15 $true
[void]($statusCard.Controls.Add($script:StateLabel))
$script:DetailLabel = New-Label '正在检查本地服务。' 22 96 620 40 10
$script:DetailLabel.ForeColor = [System.Drawing.Color]::FromArgb(96, 96, 90)
[void]($statusCard.Controls.Add($script:DetailLabel))
[void]($form.Controls.Add($statusCard))

$backupCard = New-CardPanel 32 284 676 120
[void]($backupCard.Controls.Add((New-Label '数据安全' 22 12 200 24 9)))
$script:BackupLabel = New-Label '最近备份：正在读取' 22 44 620 28 10
[void]($backupCard.Controls.Add($script:BackupLabel))
$script:BackupWarningLabel = New-Label '' 22 77 620 34 9
$script:BackupWarningLabel.ForeColor = [System.Drawing.Color]::FromArgb(156, 101, 0)
[void]($backupCard.Controls.Add($script:BackupWarningLabel))
[void]($form.Controls.Add($backupCard))

$openButton = New-LauncherButton '打开 Augura' 32 428 320
$openButton.Size = [System.Drawing.Size]::new(320, 48)
$openButton.BackColor = [System.Drawing.Color]::FromArgb(38, 38, 36)
$openButton.ForeColor = [System.Drawing.Color]::White
$openButton.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(72, 72, 67)
$openButton.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(55, 55, 51)
$openButton.Add_Click({
    try {
        $address = Get-AuguraWebAddress -ProjectRoot $ProjectRoot
        [void]([System.Diagnostics.Process]::Start($address))
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '无法打开')
    }
})
$backupButton = New-LauncherButton '立即备份' 364 428 344
$backupButton.Size = [System.Drawing.Size]::new(344, 48)
$backupButton.Add_Click({ if (-not $script:Busy) { Show-BackupDialog } })
$restoreButton = New-LauncherButton '恢复 / 换机' 32 492 320
$restoreButton.Size = [System.Drawing.Size]::new(320, 48)
$restoreButton.Add_Click({ Start-RestoreFlow })
$startButton = New-LauncherButton '启动服务' 364 492 160
$startButton.Size = [System.Drawing.Size]::new(160, 48)
$startButton.Add_Click({ Start-NativeOperation -Name '正在启动 Augura。' -Action 'start' })
$stopButton = New-LauncherButton '停止服务' 540 492 168
$stopButton.Size = [System.Drawing.Size]::new(168, 48)
$stopButton.Add_Click({ Start-NativeOperation -Name '正在停止 Augura。' -Action 'stop' })
$diagnosticButton = New-LauncherButton '导出诊断' 32 556 180
$diagnosticButton.Size = [System.Drawing.Size]::new(180, 36)
$diagnosticButton.BackColor = [System.Drawing.Color]::FromArgb(247, 247, 245)
$diagnosticButton.ForeColor = [System.Drawing.Color]::FromArgb(105, 105, 99)
$diagnosticButton.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(237, 237, 234)
$diagnosticButton.Add_Click({
    $save = [System.Windows.Forms.SaveFileDialog]::new()
    $save.Filter = '诊断包 (*.zip)|*.zip'
    $save.FileName = 'Augura-Diagnostics.zip'
    if ($save.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $path = Export-LauncherDiagnostics -ProjectRoot $ProjectRoot -Destination $save.FileName -CurrentState $script:StateLabel.Text -RecentError $script:RecentError
            [void][System.Windows.Forms.MessageBox]::Show("诊断包已导出：`n$path", '导出成功')
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '导出失败')
        }
    }
})
$script:OperationButtons = @($startButton, $stopButton, $backupButton, $restoreButton, $diagnosticButton)
foreach ($button in $script:OperationButtons) { [void]($form.Controls.Add($button)) }
[void]($form.Controls.Add($openButton))
$footer = New-Label '仅本机运行 · 原始素材保存在本地 · AI 使用你配置的模型服务' 32 612 676 30 9
$footer.ForeColor = [System.Drawing.Color]::FromArgb(125, 125, 118)
[void]($form.Controls.Add($footer))

$operationTimer = [System.Windows.Forms.Timer]::new()
$operationTimer.Interval = 500
$operationTimer.Add_Tick({
    if ($script:SetupInProgress -and (Test-Path $script:SetupStatePath)) {
        try {
            $setupState = Read-SetupState -Path $script:SetupStatePath
            $script:StateLabel.Text = '安装中'
            $script:DetailLabel.Text = Get-SetupStageText -State $setupState
        } catch {
            $script:DetailLabel.Text = '正在读取安装状态，请稍候。'
        }
    }
    if ($script:AsyncResult -and $script:AsyncResult.IsCompleted) {
        $output = @()
        $errorMessage = ''
        try {
            $result = $script:PowerShell.EndInvoke($script:AsyncResult)
            $output = @($result | ForEach-Object { $_.ToString() })
        } catch {
            $errorMessage = $_.Exception.Message
            $script:RecentError = $errorMessage
        }
        $completion = $script:OperationCompletion
        $script:PowerShell.Runspace.Dispose()
        $script:PowerShell.Dispose()
        $script:PowerShell = $null
        $script:AsyncResult = $null
        $script:OperationCompletion = $null
        Set-OperationBusy -Busy $false
        if ($completion) {
            try {
                & $completion $output $errorMessage
            } catch {
                $script:RecentError = $_.Exception.Message
                [void][System.Windows.Forms.MessageBox]::Show($form, "操作完成处理失败：$($_.Exception.Message)", '操作异常')
            }
        }
    }
})
$operationTimer.Start()
$statusTimer = [System.Windows.Forms.Timer]::new()
$statusTimer.Interval = 10000
$statusTimer.Add_Tick({ Refresh-LauncherStatus })
$statusTimer.Start()

if ($SmokeTest) {
    $script:StateLabel.Text = '正常'
    $script:DetailLabel.Text = 'Augura 已准备就绪；正在分析 2 项任务。'
    $script:BackupLabel.Text = '最近备份：2026-01-01 09:00（虚构演示）'
    $script:BackupWarningLabel.Text = ''
    $smokeTimer = [System.Windows.Forms.Timer]::new()
    $smokeTimer.Interval = 1000
    $smokeTimer.Add_Tick({
        $smokeTimer.Stop()
        if ($SmokePath) {
            $bitmap = [System.Drawing.Bitmap]::new($form.Width, $form.Height)
            $form.DrawToBitmap($bitmap, $form.ClientRectangle)
            $bitmap.Save($SmokePath, [System.Drawing.Imaging.ImageFormat]::Png)
            $bitmap.Dispose()
        }
        $form.Close()
    })
    $smokeTimer.Start()
}

$form.Add_Shown({
    if ($SmokeTest) { return }
    try {
        $healthyDeployment = Test-LauncherHealthyDeployment -ProjectRoot $ProjectRoot
        $needsSetup = Test-LauncherSetupRequired -StatePath $script:SetupStatePath -ReleaseVersionPath (Join-Path $ProjectRoot '.release-version') -EnvPath (Join-Path $ProjectRoot '.env') -HealthyDeployment $healthyDeployment
        if ($script:ResumeSetup) { $needsSetup = $true }
    } catch {
        $script:RecentError = $_.Exception.Message
        [void][System.Windows.Forms.MessageBox]::Show($form, (Get-SetupUserMessage -Code 'SETUP_STATE_INVALID'), '安装状态异常')
        return
    }
    if ($needsSetup) {
        Start-SetupFlow -ResumeSetup:$script:ResumeSetup
    } else {
        Refresh-LauncherStatus
    }
})

[void]($form.ShowDialog())
$statusTimer.Dispose()
$operationTimer.Dispose()
if ($SmokeTest) {
    $smokeTimer.Dispose()
}
$form.Dispose()
