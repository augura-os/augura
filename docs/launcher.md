# Augura Launcher（最小图形化版本）

## 启动

双击 `scripts/launcher/AuguraLauncher.cmd`。Launcher 使用系统自带 PowerShell 和 WinForms，不需要 Electron、Tauri 或额外桌面框架。

候选安装器的目标环境为 Windows 10 22H2（build 19045）或 Windows 11 23H2+（build 22631+）的 Intel/AMD x64 系统。Windows 10 22H2 仅作兼容性支持：微软常规支持已于 2025-10-14 结束，而 Docker Desktop 要求 Windows 仍处于微软服务周期内。Launcher 会提醒并询问是否继续；仅在设备仍有 ESU 等有效服务覆盖时建议继续。Windows 10 尚未完成真机认证。旧 Windows、Windows Server、32 位和 ARM64 会在系统修改前被阻止。

新安装或未完成安装会显示图形化首启向导。用户确认后，Launcher 检查环境并复用 `install.ps1` 的固定 Release 和健康检查流程。安装器会先检查并启用 Virtual Machine Platform/WSL，再安装或启动 Docker Desktop，避免按用户 Docker 安装器因 VMP 未启用而失败。需要 WSL 重启时提供“立即重启 / 稍后重启”，通过当前用户的一次性 RunOnce 自动续装。状态保存在 `AuguraLauncher/setup-state.json`，不包含密码、模型 Key 或业务内容。状态、Launcher 配置、备份摘要与诊断统一使用显式 UTF-8 读写，避免中文 Windows 的 ANSI 默认编码把有效 JSON 误判为损坏。已有 `.env` 或 `.release-version` 的既有安装不会被强制重装。

Launcher 启动时会通过 Docker Compose 项目标签发现此前已经部署的 Augura，并读取其 `working_dir` 作为项目目录。只有实际检测到健康的 API 和 Web 服务时才直接复用既有部署并跳过首启；仅有 `.env` 或安装状态文件但服务不健康时，仍会继续安装，避免全新用户的失败安装被误判为既有部署。发现健康部署后保存项目目录到 Launcher 配置。显式传入 `ProjectRoot` 时仍以指定目录为准。

候选版本用于本地产品验证。Docker、WSL2、7-Zip 和既有本地服务仍需满足 `docs/local-backup-restore.md` 的前置条件。

如果安装后点击“打开 Augura”提示找不到 `docker` 命令，原因是 Launcher 启动早于 Docker 安装，原进程没有继承新的 PATH。当前候选会在打开 Web、启动/停止、状态刷新和诊断前重新检测两种 Docker 安装路径。临时处理可先启动 Docker Desktop，再完全退出并重新打开 Launcher；仍失败时使用更新后的候选包并导出诊断。

安装尚未完成时，主界面显示“需要处理”和“继续安装”，不会提前执行 Compose 命令。安装完成后的“启动”会先检查 MinIO 本地端口；若 Windows 将端口标为占用或保留，Launcher 会为 MinIO API/控制台分配新的回环端口，更新 `.env`，再用 `docker compose up -d` 重建受影响容器并启动服务，数据卷不删除。端口绑定仍失败时会有限重试并在错误信息中保留 Compose 输出。停止按钮只执行 `docker compose stop`。

## 普通用户状态

| 状态 | 含义 |
|---|---|
| 正常 | Augura 已准备就绪；若正在分析，会显示任务数量 |
| 启动中 | 服务已启动，正在等待可用 |
| 需要处理 | 网络、模型、资源或备份需要用户处理 |
| 异常 | 服务不可用，可尝试启动或导出诊断 |

PostgreSQL、Neo4j、MinIO、Worker 等组件不向普通用户展开。诊断导出只包含白名单运行字段，不包含原始日志、素材、密钥或业务记录。

## 立即备份

1. 点击“立即备份”。
2. 选择备份位置，建议使用外接磁盘或其他独立存储。
3. 输入并确认加密密码。
4. 阅读全停提示后开始备份。
5. 等待加密、完整性验证和服务健康恢复完成。

备份位置与最近时间会显示在主界面。同一硬盘备份会显示风险提示。密码不会写入 Launcher 配置或日志。

## 恢复 / 换机

1. 点击“恢复 / 换机”并选择 `.7z` 备份包。
2. 输入备份密码。
3. Launcher 先只读验包，不停止服务或修改数据。
4. 核对备份时间、产品版本、数据范围和覆盖影响。
5. 明确选择“是”后才执行恢复。
6. 恢复前自动创建当前数据的安全备份，完成后执行健康检查。
7. 失败时展示错误和下一步指引，可导出诊断。

错误密码、损坏包和清单哈希不一致都会被拒绝。恢复期间不要强制关闭电脑或终止相关进程。

WSL 就绪检查会解析 `wsl --version` 并要求版本至少为 2.1.5，同时要求 WSL 与 Virtual Machine Platform 两个 Windows 功能明确为 Enabled。旧 inbox WSL、功能缺失或 Unknown 不会被误判为就绪。需要修复时，Launcher 先调用微软记录的 `wsl --update --web-download`；不可用或失败时，回退到经过 Microsoft Authenticode 验证的官方 WSL MSI。MSI 会生成详细日志，状态中记录 WSL/DISM/MSI 退出码和功能状态，并限制为一次重启后的自动修复。若无需重启且检查通过，会直接继续。Docker Desktop 改为使用经 Docker Authenticode 验证的官方按用户安装器，不再依赖 WinGet 源；用户仍须明确同意 Docker 许可，安装参数选择 WSL 2 后端。安装器、DISM 和 MSI 的 3010/1641 会进入重启续装，不再被当成失败；2359302 按已安装幂等处理。

Docker 与 WSL 安装包保存在 `%LOCALAPPDATA%\Augura\cache`。下载使用有限重试、超时和可用时的断点续传；不支持续传的服务器会回退到干净下载。未完成或签名不正确的文件不会运行，安装子进程有超时控制。

## 诊断

点击“导出诊断”生成 ZIP。内容包括时间、Windows build 与服务状态、Docker 版本、运行中服务名称、WSL/VMP 功能状态、`wsl --version/--status` 退出码、WSL 更新/DISM/MSI 退出码、修复次数、MinIO 映射端口、Windows 排除的 TCP 端口范围、安装阶段和错误码。它也会根据最近一次启动失败给出安全分类，例如 `HOST_PORT_BIND_FAILED`，但不会包含原始错误文本。诊断包不包含原始日志、Compose 路径、媒体、数据库记录、密钥、令牌或真实路径；原始安装日志仅保存在 `%LOCALAPPDATA%\Augura\logs`。

## 本地安全注意

- 操作进行中时，主窗口会阻止关闭，避免全停备份或恢复被中途终止。
- Launcher 配置仅保存项目目录和备份目录，不保存密码或模型 Key。
- 当前 7-Zip 命令行实现会在本机进程参数中短暂携带备份密码；不应在不可信的多用户主机上使用。
- 验包和恢复会将备份内容解压到临时目录，正常结束时删除；不要强制终止进程，并应保持系统盘和临时目录的访问安全。
- 后续正式发行需评估更安全的密码传递、加密临时空间和凭据托管方案。

## 当前边界

- 不提供自动更新或复杂升级编排。
- 不默认开启周期自动备份；安全凭据托管方案需另行验收。
- 不开放公网、云端上传或真实在线分析。
- 不替代 Web 中的图谱、收件箱、上传和业务操作。
- macOS 不在本次首发验收范围。

## 构建与验证范围

- 使用 `scripts/installer/Build-ReleaseBundle.ps1` 调用 Inno Setup 6 编译；API/Web digest 必须显式传入目标 tag 的实际镜像值，脚本生成 Release manifest、资产包和 SHA256SUMS。
- `scripts/installer/Invoke-InstallerTests.ps1` 提供 AST、核心函数和失败路径回归测试，但不替代独立 Windows/Docker 环境的首启、升级、备份和恢复验收。
- 本候选包未完成 Windows 10 真机认证，不能将 Windows 10 描述为已认证支持。
