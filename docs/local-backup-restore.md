# 本地全资产备份与恢复

> `scripts/local-backup/` 是执行引擎，`scripts/launcher/` 提供最小图形化备份、恢复和换机迁移界面。后续安装器继续复用同一引擎，普通用户无需输入命令。

## 数据范围

备份包包含：

- PostgreSQL 业务数据。
- Neo4j 图谱。
- MinIO 对象数据。
- `uploads/` 上传文件。
- `docs/case-rulings.json` 人工裁决文件。
- 必要配置、版本清单、Alembic 迁移版本和逐文件 SHA256。

备份包使用 7-Zip AES-256 并加密文件头。密码由用户保管；遗失密码可能导致备份无法恢复。密码、模型 Key 和业务内容不得写入日志或诊断包。

## 前置条件

- 候选运行环境为 Windows 10 22H2（19045）或 Windows 11 23H2+（22631+）x64；Windows 10 仍需真实环境认证，当前不视为已正式支持。
- Docker Desktop 和 Compose 可用，相关服务运行正常。
- 已安装 7-Zip；建议使用官方当前版本，不要从不可信来源下载。
- 没有 `pending` 或 `running` 的分析任务。备份不会主动中断运行中的任务。
- 输出位置有足够空间，并由用户控制。

## 全停式行为

Neo4j Community 使用离线 dump。备份会停止 Web/API/Worker 写入并停止 Neo4j 主容器，再导出全部资产。完成后按初始状态恢复服务并执行健康检查。

恢复会先验证备份包，再创建当前数据的安全备份。覆盖数据需要显式确认。失败时会报告安全备份位置并保持写入服务停止，避免应用继续接收数据；先检查失败阶段，再决定重试或从安全备份恢复。

## 手动备份

在仓库根目录执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/local-backup/Backup.ps1
```

默认输出到用户目录下的 `AuguraBackups`。正式使用时应通过 `-BackupRoot` 选择外接磁盘或其他用户控制的独立位置：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/local-backup/Backup.ps1 -BackupRoot "E:\AuguraBackups"
```

备份与原数据位于同一硬盘时，不能充分应对硬盘损坏。

## 恢复

先检查备份时间、版本、位置和覆盖影响，再显式确认：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/local-backup/Restore.ps1 -ArchivePath "E:\AuguraBackups\<backup>.7z" -ConfirmRestore
```

恢复流程：

1. 验证密码、加密包、归档内相对路径、清单和逐文件哈希；拒绝绝对路径、路径越界和链接条目。
2. 检查必要文件、版本和空间。
3. 自动创建当前数据的安全备份。
4. 停止相关服务并恢复全部资产。
5. 重启并检查服务健康。
6. 失败时保持写入服务停止，并保留安全备份位置和后续处理指引。

服务停止不会自动跳过安全备份：系统会先尝试启动服务并备份当前可读数据。只有当前数据已损坏、确实无法安全备份时，才可在 Launcher 的二次确认中选择灾难恢复；命令行等价入口为显式添加 `-SkipSafetyBackup`。跳过安全备份会覆盖当前数据，不属于默认恢复路径。

## RPO / RTO

- 升级前强制备份的恢复点覆盖升级前已保存的数据。
- 开启每日自动备份且最近一次成功时，目标 RPO 不超过 24 小时。
- 仅手动备份时不承诺固定 RPO，界面必须显示最近成功备份时间。
- RTO 必须先按统一数据规模实测，再形成产品承诺。
- 试点基准建议约 500 条素材、100 条人工关系修正和若干裁决，同时记录实际文件体积。
- 分别记录备份、验证、恢复和换机恢复的 P50/P90 与停机窗口。

## Launcher 调用契约与当前实现

Launcher 普通视图只显示：正常、启动中、需要处理、异常。底层组件状态只进入高级诊断。当前 `AuguraLauncher.ps1` 已提供这些操作，`Inspect.ps1` 在恢复确认前只读验包并返回版本、时间和内容范围。

备份/恢复接口需提供：

- 操作进度和当前阶段。
- 最近成功备份时间、位置和失败原因。
- 独立备份位置、可用空间和保留策略。
- 恢复版本、时间、范围和影响确认。
- 图形化恢复、换机迁移和失败后的下一步操作。

不得要求普通用户理解 PostgreSQL、Neo4j、MinIO、Docker 或 PowerShell。

安全限制：7-Zip 密码会短暂出现在本机进程参数中；验包和恢复会全量解压到临时目录并在正常结束时删除。不得在不可信的多用户主机上执行，不要强制终止进程。后续正式发行需继续加强密码传递与临时加密存储。

## 验证状态

`scripts/installer/Invoke-InstallerTests.ps1` 已覆盖部分归档路径、核心函数和失败路径回归，但仍不等于隔离 Compose 验收。正式发布前应在独立 Windows 环境中使用虚构数据验证加密、错误密码、清单路径拒绝、恢复中断和安全备份恢复；验证不得使用生产容器、生产卷、真实素材或真实凭证。
