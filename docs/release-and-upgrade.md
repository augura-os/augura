# 固定版本发行、升级与恢复

## 发行原则

- 公开发行必须来自明确语义化 tag。
- `latest` 只用于开发便利，不是用户安装或升级通道。
- 安装器不再从 `main` 裸取部署文件。
- 每次发行生成 `release-manifest.json`、`release.env`、固定 `docker-compose.release.yml` 和 `SHA256SUMS`。
- 清单记录组件版本、镜像 digest、Alembic head、升级范围、部署文件哈希和签名状态。
- 本地修改的部署文件不得被静默覆盖；升级必须显式触发。

## 生成器

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/installer/Build-ReleaseBundle.ps1 -OutputDir "<发行输出目录>" -Version vX.Y.Z -ApiDigest "<实际 API digest>" -WebDigest "<实际 Web digest>"
```

生成器要求：

- tag 与 `apps/api/app/version.py` 的 `APP_VERSION` 一致。
- API/Web、PostgreSQL、Neo4j、MinIO/mc 都有固定 digest。
- 不接受 `latest`、缺失 digest、重复资产或版本不一致。
- 渲染 Compose 时移除开发 `build` 块，只保留固定镜像引用。
- 复制发行脚本并保留相对目录，避免同名文件覆盖。

`.github/workflows/publish-images.yml` 只在真实 tag 推送后构建并发布 API/Web 镜像。工作流不会生成或公开完整安装候选包；维护者必须在工作流成功后读取实际镜像 digest，再运行 `scripts/installer/Build-ReleaseBundle.ps1` 生成候选包并上传 GitHub Release。

如需自动同步 TCR，在仓库 Settings → Secrets and variables → Actions 中配置：

- Variables：`TCR_MIRROR_REGISTRY`，值为完整 Registry + namespace，例如 `ccr.ccs.tencentyun.com/augura`。
- Secrets：`TCR_USERNAME`、`TCR_PASSWORD`，使用可轮换的 Registry 专用凭证。

配置后，`sync-tcr` 会在 GHCR 发布成功时复制 API/Web 并比较 manifest digest。发布镜像关闭 `docker/build-push-action` 默认 provenance 附件，避免 TCR 个人版复制 attestation-manifest 时出现协议错误。未配置变量时该任务跳过。发布含 TCR 候选的版本前，必须确认任务实际执行成功，并在退出 Registry 登录后验证匿名拉取；不得把跳过的同步任务视为完成。

`rerun --failed` 可能继续复用旧工作流定义。若需要用最新配置重建一个已存在的 tag，请在 Actions 的 Publish images 中选择 Run workflow，并显式填写 `release_tag`，例如 `v0.14.2`；这会基于最新工作流执行，不移动 tag 或覆盖 Release 资产。

TCR 同步使用 `crane copy -j 1` 进行单并发注册表分块上传，降低大层并行流对目标 Registry 的压力，最多重试 3 次，并以 `crane digest` 比较源和目标。crane 二进制按固定版本下载并执行 SHA256 校验，避免只替换复制工具却放松供应链校验。单并发只能降低失败概率，不能替代 Registry 与网络链路的实际验证。



## Beta 包验证

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/installer/Invoke-InstallerTests.ps1
```

验证脚本语法、核心函数、隐私边界和已覆盖的失败路径。`Build-ReleaseBundle.ps1` 另生成清单、资产大小和 SHA256SUMS；发布前必须逐项核对实际文件哈希。开源 Beta 不要求 Authenticode 证书，但不采用正式商业发行流程。

## 安装校验

Windows 安装器默认选择最新的完整稳定 Release；如果 GitHub 的最新 Release 缺少 `release-manifest.json`、固定 Compose 或环境模板附件，会回退到最近一个附件齐全的稳定版，并在安装完成时显示实际安装版本。显式设置 `AUGURA_RELEASE_VERSION` 时严格使用指定版本，不做版本回退。安装器下载清单指定的 Compose 与环境模板并校验 SHA256；环境模板也可从同一 tag 的源码取得，但必须通过相同的 SHA256 校验。任何校验不匹配都必须终止安装。

可显式指定 `AUGURA_RELEASE_VERSION` 固定安装版本。自定义/备用下载源仍必须提供同一清单并通过相同校验，不能因镜像站而免除 digest 验证。

Docker 引擎已健康时，Windows 安装器跳过 WSL2 安装检查；非交互升级遇到 WSL2 不可用会停止，不自动修改系统组件。硬件检查优先识别 `HypervisorPresent`，避免 Hypervisor 已运行时 WMI 将 SLAT/固件虚拟化误报为 False。WSL2 安装后如需重启，安装器以退出码 10 结束，升级器不得将其报告为成功。安装完成前会分别检查 API 与 Web 首页；`AUGURA_API_HEALTH_URL` 和 `AUGURA_WEB_HEALTH_URL` 可覆盖隔离环境的健康检查地址。Launcher 首次安装成功后自动打开 Web 页面；非交互模式不自动打开浏览器。

离线或隔离环境可显式设置 `AUGURA_USE_PRELOADED_IMAGES=1`，跳过在线 pull 并使用本机已有镜像。Compose 仍按清单中的固定 digest 启动；缺少对应镜像时启动会失败，因此该选项不会绕过镜像固定或资产哈希校验。

首次拉取前，安装器会以带超时的 `/v2/` 小请求比较官方源与候选 Registry。新版发行清单可为 API/Web、PostgreSQL、Neo4j、Silo 记录官方地址、完整 Registry + namespace 的候选地址和公共备用地址；安装器逐个尝试候选源，每个来源都必须提供清单中的相同 digest。直连不可用，或直连超过 2 秒且至少比候选 Registry 慢 50% 时优先候选源。旧版清单仍使用 `AUGURA_IMAGE_MIRROR`（默认 `ghcr.nju.edu.cn`）回退 API/Web。可用 `AUGURA_FORCE_IMAGE_MIRROR=1` 强制候选源，或 `AUGURA_DISABLE_IMAGE_MIRROR=1` 禁用该偏好；测速只决定访问路径，不放宽 digest 校验。

Windows Beta 启动器会在验证发行清单和固定 Compose 的 SHA256 后，额外写入 `.augura-storage-compat.yml`。上游 MinIO Community 已停止提供预构建社区发行物，旧发行版 Compose 中的 `minio/minio` 和 `minio/mc` Docker Hub 引用可能已无法拉取；启动器因此把这两个服务映射到固定 digest 的 PGSTY SILO 镜像。安装器直接调用运行中 Silo 容器内置的 mcli，通过临时 env-file 和标准输入创建素材桶、应用账号并授权，不再下载独立 Windows mcli。临时凭据文件和容器内客户端配置在结束后删除。原始发布资产不会被改写；仅对运行时端口映射所做的本地修改会同步记录到本地哈希文件。

当前固定容器版本为 `RELEASE.2026-11-12T00-00-00Z`：SILO `sha256:c20d112390b9a9ce8c11b8af95ad35bcaa62f4759663c09c936cd8d2b511f329`。更换兼容版本必须复核发行来源、digest、应用的 S3/IAM 初始化流程，再更新启动器。

## 升级前强制备份

`scripts/upgrade-local.ps1` 先调用 `scripts/local-backup/Backup.ps1`。没有成功生成的加密备份时，升级必须停止。

升级器优先使用 `AUGURA_HOME` 或用户目录中的实际安装位置；从源码目录执行其他安装位置时，必须传 `-ProjectRoot <实际安装目录>`。同一目录与目标版本会传给安装器，结束后恢复调用方环境。

Windows 安装器在健康检查成功后写入 `.release-version`。同一版本重装不需要升级确认；版本变化必须由 `upgrade-local.ps1` 在备份成功后设置确认标记，直接运行安装器不能绕过。没有版本记录的既有安装以 `legacy-unversioned` 表示，只有发行评审明确认证该来源后才能升级。

清单 `upgrade.from_versions` 为空表示尚未认证任何来源版本，不表示可以从任意版本升级。实际升级范围需在发行评审中显式填写。shell 安装脚本尚无等价的全资产升级流程，不得作为已认证升级入口。

`scripts/installer/Invoke-InstallerTests.ps1` 覆盖安装器核心函数与部分合成故障路径，但不等同于真实 Docker 旧版本、迁移和业务数据验收。

升级失败后：

- 显示安全备份位置。
- 不将重启旧镜像描述为数据库回滚。
- 需要恢复时，使用经过验证的恢复流程，并明确数据覆盖影响。
- 不可逆迁移必须在发行说明中标注。

## Windows 开源 Beta 安装器

`scripts/installer/Augura-Setup.iss` 使用 Inno Setup 6，候选目标为 Windows 10 22H2（19045）或 Windows 11 23H2+（22631+）的 Intel/AMD x64 系统，按当前用户安装，并提供英文安装向导、中文 Launcher、开始菜单和可选桌面入口。Windows 10 尚未完成真实环境认证。安装器只部署经过复核的脚本与文档，不打包测试脚本，不引入完整桌面运行时。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/installer/Build-ReleaseBundle.ps1 -OutputDir "<Beta 输出目录>" -ApiDigest "<目标 tag 的实际 API digest>" -WebDigest "<目标 tag 的实际 Web digest>" -MirrorRegistry "ccr.ccs.tencentyun.com/augura" -CompileExe
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/installer/Invoke-InstallerTests.ps1
```

构建版本必须与 `APP_VERSION` 一致，产物名称包含 `Beta`，构建清单记录大小、SHA256、最低 Windows 版本、目标支持矩阵及 Windows 10 认证状态。隔离测试使用单独目录，不替代真实 Windows 10/11 首启验收。卸载删除安装器部署的程序文件，默认保留 `.env`、uploads 和 Docker 数据卷；彻底删除业务数据不在当前 Beta 中自动执行。

安装器复用 `install.ps1` 的固定 Release、资产哈希和升级门禁。Beta 不采购代码签名证书，界面和文件名只标注 `Beta`。仍按现有 `LICENSE` 和隐私说明使用，不把 Beta 描述为经过完整企业验收的商业版本。

## 可选签名

`scripts/release/sign-artifact.ps1` 保留为未来的可选签名工具。当前开源 Beta 不要求证书、不生成真实签名，也不因此阻止用户下载。

## 真实镜像隔离升级验收

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/release/Invoke-UpgradeIsolatedTests.ps1 -TestRoot "<独立测试目录>" -PythonPath "<Python 路径>"
```

该演练从 Git 标签还原 `v0.11.1` 和 `v0.12.0` 部署，使用 GHCR 已发布镜像及固定 digest，并覆盖 0021–0024 的真实数据库迁移。测试数据全部虚构。正常路径验证业务素材、Neo4j、MinIO、uploads、裁决和版本记录；故障路径把 API 映射到另一端口，使目标健康检查失败，再使用升级前备份恢复并逐项核验。隔离项目使用独立 Compose 名称、端口和数据卷，结束后删除测试容器与卷。

报告写入 `<独立测试目录>/upgrade-isolated-test-report.json`。该脚本只认证这条明确测试过的升级路径，不自动认证其他来源版本，也不替代干净 Windows 10/11 的非开发者验收。

## 官网与下载中心候选

`website/` 是无框架、无外部字体或脚本依赖的静态单页，可直接导出到静态托管。产品截图来自现有公开文档，Launcher 使用明确标注的虚构演示；不包含业务 API、上传、模型调用或静态交互 Demo。

```powershell
python -m http.server 4173 --bind 127.0.0.1 --directory website
```

`download.json` 在 Beta 下载配置中同时提供 `status=ready`、`channel=beta`、一致的语义化版本、64 位 SHA256 和 HTTPS 下载地址，页面才开放下载。配置缺失或校验失败保持关闭。Beta 不要求签名状态字段，但仍必须提供真实安装包、版本和哈希，不链接空资产。

## 验证边界

合成测试使用虚构版本、镜像、digest 和数据。真实镜像演练也只使用虚构业务数据。隔离测试不得使用生产端口、数据卷、真实素材或真实凭证。发行成功不能只看镜像构建成功，还必须验证安装输入、备份恢复和升级失败路径。
