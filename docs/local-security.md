# 本地 API 安全基线

## 边界

Augura 默认仅在本机运行。本地访问令牌用于降低其他网页、跨站请求和 DNS rebinding 对本机 API 的风险，不是云端账户认证，也不提供多租户隔离。不得据此将服务直接暴露公网。

## 认证与请求校验

Compose 本地运行显式开启 `AUGURA_LOCAL_AUTH_REQUIRED=true`：

- 除 `/`、`/docs`、`/openapi.json` 的 GET/HEAD 外，业务接口要求 `Authorization: Bearer <token>`。
- 设置、媒体、上传、图谱、合并和管理接口均受保护。
- Host 默认仅允许 `localhost`、`127.0.0.1`、`::1`。
- Origin 使用显式 allowlist，OPTIONS 交给 CORS 处理。
- 强制认证开启但令牌为空时，应用返回明确配置错误，不静默降级。

## 令牌传递

- 安装器使用密码学安全随机数生成器创建 256 位随机令牌，并写入本地 `.env`。
- Nginx 在服务端代理 API 时注入 Bearer 头，浏览器不持久保存令牌。
- Vite 开发代理从 `AUGURA_LOCAL_API_TOKEN` 环境变量读取并注入。
- 令牌不得进入前端 bundle、URL、日志、诊断包或 Git。
- 修改令牌后需要重建/重启相关容器，使 API 和代理保持一致。

## 配置

- `AUGURA_LOCAL_API_TOKEN`
- `AUGURA_LOCAL_AUTH_REQUIRED`
- `AUGURA_LOCAL_ALLOWED_HOSTS`
- `AUGURA_LOCAL_ALLOWED_ORIGINS`

测试默认不强制认证，以避免既有合成测试依赖真实本地配置；生产 Compose 路径必须显式开启。

## 验证

`apps/api/tests/test_local_security.py` 使用合成应用和虚构令牌，覆盖：

- 无令牌、错误令牌和正确令牌。
- 公共文档与受保护媒体/变更接口。
- Host/Origin 拒绝与允许。
- 缺令牌配置错误。
- 非 HTTP scope 透传。
- Compose 环境变量别名。
- Nginx 服务端模板注入。

隔离 Compose 测试 additionally 验证 Web、文档、认证、Host/Origin 以及日志和前端产物的令牌不泄漏；不得使用生产端口、数据卷或真实凭证。
