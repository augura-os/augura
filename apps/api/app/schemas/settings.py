"""Settings DTOs — AI provider configuration (OpenAI-compatible)."""

from __future__ import annotations

from typing import Any

from pydantic import BaseModel, Field


class SettingsInfo(BaseModel):
    api_key_set: bool
    api_key_masked: str
    base_url: str
    vision_model: str
    embedding_model: str
    # embedding 后端三态（off/provider/local，默认 local；shadow 只写入，
    # attach 判定恒走文本通道）；provider 态用上面的 embedding_model
    embedding_backend: str = "local"
    # 当前生效的 embedding 模型 id（只读；切换时存量向量自动失效清空）
    embedding_model_active: str = ""
    # 判定采样温度（0–1，默认 0.7；自洽投票依赖采样随机性）
    judge_temperature: float = 0.7
    telemetry_enabled: bool
    telemetry_instance_id: str
    # 合并自动执行开关（默认开；开启后指纹卡规则判同 + 视频物证通过的
    # 候选对不再只写建议，由 judge_pipeline 直接执行并标 auto:）
    merge_auto_enabled: bool = True
    # 观察对自动结案默认关闭；须由独立判例认证后显式开启
    observation_auto_close_enabled: bool = False
    # 指标配置（v0.11）：显示 profile / 参与判定的指标 / 阈值
    metric_profile: list[str] = []
    judge_metrics: list[str] = []
    metric_thresholds: dict[str, float] = {}
    # 分市场阈值覆盖（市场标签 → 阈值键 → 值；空 = 跟随全局/品类档）
    market_thresholds: dict[str, dict[str, float]] = {}
    # 项目品类（v0.12 onboarding 设置；"" = 未设置）
    project_category: str = ""
    # 文件名市场前缀（v0.12 脱敏配置化；见 services/markets）
    market_prefixes: list[str] = []
    # 规范市场码表（码 → 展示名；Settings 页预置分市场阈值行用）
    market_codes: dict[str, str] = {}
    # 创意评分与生命周期（v0.13）：四要素权重 / 归档阈值 / 总开关
    score_weights: dict[str, float] = {}
    archive_score_threshold: float = 30.0
    archive_idle_days: int = 7
    lifecycle_auto_enabled: bool = True
    # 产品事实（Creative Lab M1）：诊断 prompt 注入用；{} = 未配置
    product_facts: dict[str, object] = {}


class ProductFactsImportResult(BaseModel):
    """POST /settings/product-facts/import：产品资料文件的解析结果（不落库）。"""

    # LLM 抽取出的产品事实（固定六键，缺省为空值）
    product_facts: dict[str, object] = {}
    # 抽取文本字符数（截断前）
    extracted_chars: int
    # 抽取文本超过上限被截断
    truncated: bool


class AiModelsInfo(BaseModel):
    """GET /settings/ai/models：端点可用的模型 id 列表。"""

    models: list[str]


class AiTestRequest(BaseModel):
    """POST /settings/ai/test：支持传表单草稿（api_key/base_url/vision_model）实时测试，不写库。"""

    vision_model: str | None = None
    api_key: str | None = None
    base_url: str | None = None


class AiTestResult(BaseModel):
    ok: bool
    # message 保留中文旧文案作 legacy fallback；前端优先按 code + params 渲染
    message: str
    code: str = ""
    params: dict[str, object] = Field(default_factory=dict)


class SettingsUpdate(BaseModel):
    # All fields optional: send only what changed. Empty api_key = keep current.
    api_key: str | None = None
    base_url: str | None = None
    vision_model: str | None = None
    embedding_model: str | None = None
    embedding_backend: str | None = None
    judge_temperature: float | None = None
    telemetry_enabled: bool | None = None
    merge_auto_enabled: bool | None = None
    observation_auto_close_enabled: bool | None = None
    metric_profile: list[str] | None = None
    judge_metrics: list[str] | None = None
    metric_thresholds: dict[str, float] | None = None
    market_thresholds: dict[str, dict[str, float]] | None = None
    project_category: str | None = None
    score_weights: dict[str, float] | None = None
    archive_score_threshold: float | None = None
    archive_idle_days: int | None = None
    lifecycle_auto_enabled: bool | None = None
    market_prefixes: list[str] | None = None
    # 产品事实（Creative Lab M1）。故意收 Any：形状错误（非 dict/未知键/
    # 键值类型错）要在路由层统一报 400，而不是 pydantic 422
    product_facts: Any = None
