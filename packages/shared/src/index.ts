/**
 * Augura shared types — the single TS source of truth for the API contract
 * defined in docs/AGENT_SPEC.md §3/§4. Pure source package, no build step.
 * Consumed by apps/web via the `@shared` alias (tsconfig paths + vite alias).
 */

// ---------------------------------------------------------------------------
// Envelope (§3): every endpoint returns { success, data, message }
// ---------------------------------------------------------------------------

export interface ApiResponse<T> {
  success: boolean;
  data: T | null;
  message: string;
  /** i18n 结构化错误码（仅失败响应携带；前端查 error.<code> 模板渲染） */
  code?: string;
  /** 模板插值参数（原始值，前端自行格式化） */
  params?: Record<string, unknown>;
}

// ---------------------------------------------------------------------------
// Assets (§3)
// ---------------------------------------------------------------------------

export type FileType = "video" | "image" | "excel";

export type AnalysisStatus = "pending" | "processing" | "completed" | "failed" | "none";

/** GET /assets list item. */
export interface AssetListItem {
  id: string;
  filename: string;
  file_type: FileType;
  thumbnail_url: string | null;
  created_at: string;
  analysis_status: AnalysisStatus;
  creative_name: string | null;
  /** AI confidence (0-1); null when no analysis. < 0.7 needs human review. */
  confidence: number | null;
  /** 所属 creative 的生命周期（active/watch/archived）；未归族为 null */
  lifecycle_state: string | null;
}

/** Asset object embedded in GET /assets/{id}. */
export interface Asset {
  id: string;
  filename: string;
  file_type: FileType;
  media_url: string | null;
  thumbnail_url: string | null;
  created_at: string;
  analysis_status: AnalysisStatus;
}

/** Performance row parsed from a Facebook Excel export (§6). */
export interface PerformanceRecord {
  id: string;
  asset_id: string | null;
  creative_name: string | null;
  date: string | null;
  impressions: number | null;
  clicks: number | null;
  spend: number | null;
  installs: number | null;
  /** UA priority metrics (null when the export lacks the column). */
  payers: number | null;
  /** spend / payers. */
  cost_per_payer: number | null;
  /** D1 ROAS as a ratio (0.02 = 2%). */
  d1_roas: number | null;
  /** D3 ROAS as a ratio (0.06 = 6%). */
  d3_roas: number | null;
  /** 次留 (D1 retention) as a ratio (0.35 = 35%). */
  d1_retention: number | null;
  cpi: number | null;
  ipm: number | null;
  /** 优化方式（install/aeo/vo；null = 旧数据/该列缺失），详情页按它分组展示 */
  optimization_type?: string | null;
  raw: Record<string, unknown> | null;
}

/** Creative info embedded in GET /assets/{id}. */
export interface CreativeInfo {
  id: string;
  name: string;
}

/** GET /assets/{id} payload: { asset, analysis, tags, creative, performance }. */
export interface AssetDetail {
  asset: Asset;
  analysis: AnalysisResult | null;
  tags: string[];
  creative: CreativeInfo | null;
  performance: PerformanceRecord[];
  /** Which engine produced the analysis (null when none). */
  engine_version: string | null;
}

// ---------------------------------------------------------------------------
// AI analysis (§4 — strict JSON schema)
// ---------------------------------------------------------------------------

export interface AnalysisResult {
  summary: string;
  hook: string;
  conflict: string;
  gameplay: string;
  reward: string;
  characters: string[];
  environment: string[];
  emotion: string[];
  tags: string[];
  /** Reskin factors (boundary-rules §3.3); decide only the Variant layer. */
  variant_factors: string[];
  creative_name: string;
  confidence: number;
}

// ---------------------------------------------------------------------------
// Graph (§3, §7)
// ---------------------------------------------------------------------------

export type GraphNodeType = "creative" | "variant" | "asset" | "tag" | "dna";

export type GraphEdgeType = "HAS_VARIANT" | "HAS_ASSET" | "HAS_TAG" | "SIMILAR_TO" | "HAS_CREATIVE";

// ---------------------------------------------------------------------------
// Creative recommendations (GET /creatives/recommendations)
// ---------------------------------------------------------------------------

export type RecommendationAction = "KEEP" | "ITERATE" | "PAUSE" | "ARCHIVE";

export interface RecommendationMetrics {
  spend: number;
  payers: number;
  installs: number;
  cpp: number | null;
  roas: number | null;
  cpi: number | null;
  ipm: number | null;
  days_idle: number | null;
  recent_spend: number;
  recent_cpp: number | null;
  variant_count: number;
  /** 可选判定指标（judge_metrics 开启后由后端给出） */
  d3_roas?: number | null;
  d1_retention?: number | null;
}

/** 结构化补充理由（brief.bit.<code> 模板渲染；缺模板时回退中文 reasons） */
export interface ReasonBit {
  code: string;
  params: Record<string, number | string | null>;
}

export interface RecommendationItem {
  creative_id: string;
  creative_name: string;
  dna_code: string | null;
  dna_name: string | null;
  action: RecommendationAction;
  reasons: string[];
  metrics: RecommendationMetrics;
  /** Creative Score 总分（0-100）+ 四要素拆解 */
  score: number | null;
  score_breakdown: Record<string, number>;
  /** 生命周期：active / watch / archived */
  lifecycle_state: string;
  /** 货币化优先级：≈ 每日价值金额（priority_dollars）+ 方向把握（confidence 0-1） */
  priority_dollars: number;
  confidence: number;
  /** 结构化判定：前端按 reason_code + reason_params 渲染 i18n 决策句 */
  reason_code: string;
  reason_params: Record<string, number | string | null>;
  /** 补充理由（只读上下文）；空或缺模板时前端回退 reasons[1:] 中文文案 */
  reason_bits?: ReasonBit[];
  /** 赢家七分类标签（LabelCode；前端 brief.label.<code> 渲染，缺模板回退原码） */
  labels?: string[];
  /** 主优化方式（install/aeo/vo；"" = 未知，判定回落 aeo 口径）；卡片徽章用 */
  optimization_type?: string;
  /** 非主桶消耗合计（混用素材中未参与本次判定的部分；>0 时有 mixed_objectives bit） */
  mixed_spend?: number;
}

export interface RecommendationReport {
  generated_at: string;
  date_min: string | null;
  date_max: string | null;
  items: RecommendationItem[];
}

// ---------------------------------------------------------------------------
// Review queue (GET /review/queue)
// ---------------------------------------------------------------------------

export type ReviewKind = "low_confidence" | "dna_unassigned" | "merge_candidate" | "observation_pair" | "pending_verdict" | "derivation_review" | "archive_suggestion" | "market_conflict" | "threshold_calibration" | "market_detect" | "family_bootstrap" | "auto_brake" | "rule_keyword" | "distribution_hint";

export interface FamilyMember {
  id: string;
  name: string;
  preview_asset_id?: string | null;
}

/** 智能建族提案负载（judge_suggestions kind="family_bootstrap"） */
export interface FamilyProposal {
  suggestion_id: string;
  name: string;
  core_mechanic: string;
  hook_prototype: string;
  narrative_structure: string;
  /** 识别特征词（同义写法/换皮词） */
  keywords: string[];
  members: FamilyMember[];
  /** 挂接提案：并入这个已确认家族（不建族）；null = 新建家族提案 */
  existing_dna_code: string | null;
}

/** 规则词建议负载（judge_suggestions kind="rule_keyword" 的 reason JSON） */
export interface RuleKeywordProposal {
  suggestion_id: string;
  /** "mechanic" | "hook" | "generic" */
  target: string;
  word: string;
  score: number;
  same_pair_rate: number;
  cross_pair_rate: number;
  support: number;
  learned_at: string;
}

export interface ReviewItem {
  kind: ReviewKind;
  title: string;
  reason: string;
  /** i18n：前端查 inbox.reason.<code> / inbox.title.<code> 模板插值渲染；
   * 缺模板或 code 为空时回退 reason/title 旧文案 */
  reason_code?: string | null;
  reason_params?: Record<string, number | string | null>;
  creative_id: string | null;
  creative_name: string | null;
  asset_id: string | null;
  related_creative_id: string | null;
  related_creative_name: string | null;
  /** 合并候选素材预览（kind="merge_candidate" 时携带；左右各首个变体的素材） */
  preview_asset_id: string | null;
  related_preview_asset_id: string | null;
  derivation_id: string | null;
  /** 短名展示：市场标签 + 文件名尾部区分段（裂变待判定） */
  source_label: string | null;
  target_label: string | null;
  factor: string | null;
  /** LLM 预裁建议（自洽性采样） */
  suggestion: string | null;
  suggestion_votes: number | null;
  suggestion_reason: string | null;
  suggested_dna_id: string | null;
  /** 智能建族提案（kind="family_bootstrap" 时携带） */
  family: FamilyProposal | null;
  /** 规则词建议（kind="rule_keyword" 时携带） */
  rule_keyword: RuleKeywordProposal | null;
  observation_status?: string | null;
  observation_waiting_reason?: string | null;
  next_evaluation_at?: string | null;
  observation_evidence?: Record<string, unknown>;
}

export interface ObservationPage {
  items: ReviewItem[];
  total: number;
}

export interface InterventionWeek {
  week_start: string;
  human_rulings: number;
  new_creatives: number;
  /** 人工裁决数 ÷ 新素材数；分母为 0 时为 null（没分母 ≠ 密度 0） */
  density: number | null;
}

/** 人工介入密度：近 12 周序列（旧→新）+ 本周当前值（半RSI 验收指标） */
export interface InterventionDensity {
  weeks: InterventionWeek[];
  current: InterventionWeek | null;
}

/** hub 偏斜监控（embedding 设计 §3.5）：自动 attach 次数按族的分布；
 * top_share（最大族占比）突然变大 = 均值代表向量的 hub 引力在作祟 */
export interface HubSkew {
  attach_total: number;
  creatives_with_attaches: number;
  top_creative_name: string | null;
  top_count: number;
  top_share: number;
}

export interface JudgeKindStats {
  auto_total: number;
  override_rate: number;
  /** 无已决建议时为 null（没数据 ≠ 0% 采纳） */
  acceptance_rate: number | null;
}

/** 稳态增量扩族提示：散点攒够一批且无未处理提案时 suggest=true */
export interface FamilyBootstrapHint {
  /** 未归族（dna_id IS NULL）且有分析结果的 creative 数 */
  unassigned: number;
  /** 未处理的智能建族提案数（>0 时卡片已在收件箱，不再催） */
  pending_proposals: number;
  suggest: boolean;
}

export interface ReviewQueue {
  generated_at: string;
  low_confidence: ReviewItem[];
  dna_unassigned: ReviewItem[];
  merge_candidates: ReviewItem[];
  merge_candidates_total?: number;
  ai_split_merges?: ReviewItem[];
  observation_pairs: ReviewItem[];
  observing_pairs_total: number;
  observation_sync_status: string;
  observation_sync_error?: string | null;
  pending_verdicts: ReviewItem[];
  derivation_reviews: ReviewItem[];
  /** 建议归档（score 低 + 长期无消耗；人工确认才归档） */
  archive_suggestions: ReviewItem[];
  /** 市场存疑（文件名前缀 × 分析标签冲突；仅提示人工核对文件名） */
  market_conflicts: ReviewItem[];
  /** 合并阈值校准建议（修正驱动；人工在 Settings 改阈值生效） */
  threshold_calibrations: ReviewItem[];
  /** 检测到的未配置市场前缀（Settings 页一键加入） */
  market_detects: ReviewItem[];
  /** 智能建族提案（LLM 批量划分，人工逐族确认/跳过） */
  family_bootstraps: ReviewItem[];
  /** 刹车通知（judge 改判率超限自动降级/回落恢复，纯告知） */
  auto_brakes: ReviewItem[];
  /** 规则词建议（人工改判挖出的候选词，确认才落 settings 词表） */
  rule_keywords: ReviewItem[];
  /** 定性分发诊断（份额视角，仅建议级；数据源为最新 verdict 快照） */
  distribution_hints: ReviewItem[];
  /** 稳态增量扩族提示（散点攒够一批时建议运行智能建族） */
  family_bootstrap_hint: FamilyBootstrapHint;
  /** 各建议类别（judge_suggestions.kind）的改判率/采纳率摘要 */
  judge_stats: Record<string, JudgeKindStats>;
  /** 人工介入密度（每周人工裁决数 ÷ 新素材数；分母 0 时 density 为 null） */
  intervention_density: InterventionDensity;
  /** hub 偏斜监控（自动 attach 次数按族的分布，收件箱顶部展示） */
  hub_skew: HubSkew;
}

// ---------------------------------------------------------------------------
// Derivations / evolution (GET /creatives/{id}/evolution, /derivations)
// ---------------------------------------------------------------------------

export type DerivationVerdict = "pending" | "positive" | "negative";
export type DerivationFactor =
  | "intro-sticker"
  | "language-market"
  | "aspect-ratio"
  | "voiceover-copy"
  | "brand-endcard"
  | "character-reskin"
  | "reward-reskin"
  | "live-action-vs-animation"
  | "remake"
  | "unknown";

export interface Derivation {
  id: string;
  source_variant_id: string;
  target_variant_id: string;
  factor: string;
  verdict: DerivationVerdict;
  note: string;
}

export interface VariantBrief {
  variant_id: string;
  name: string;
  filename: string;
  spend: number;
  payers: number;
  cpp: number | null;
  roas: number | null;
}

export interface EvolutionStep {
  derivation: Derivation;
  source: VariantBrief;
  target: VariantBrief;
  cpp_delta: number | null;
  roas_delta: number | null;
}

export interface EvolutionChain {
  creative_id: string;
  steps: EvolutionStep[];
  pending_count: number;
}

// ---------------------------------------------------------------------------
// DNA families (GET /dnas, PUT /creatives/{id}/dna)
// ---------------------------------------------------------------------------

export interface DnaFamily {
  id: string;
  code: string;
  name: string;
}

export interface GraphNodeDTO {
  id: string;
  type: GraphNodeType;
  label: string;
  ref_id: string;
  /** creative 节点的生命周期；其他类型为 null */
  lifecycle_state?: string | null;
}

export interface GraphEdgeDTO {
  id: string;
  source: string;
  target: string;
  type: GraphEdgeType;
}

/** GET /graph payload, rendered by React Flow. */
export interface GraphResponse {
  nodes: GraphNodeDTO[];
  edges: GraphEdgeDTO[];
}

// ---------------------------------------------------------------------------
// Creative Lab (M1) — 竞品参考拆解：观察层 / 六要素定性诊断 / 产品事实
// ---------------------------------------------------------------------------

/**
 * 产品事实（settings 键 product_facts）：诊断 prompt 注入用。
 * 键全可选，缺键 = 该项未配置；诊断对缺失项列清单而非编造。
 */
export interface ProductFacts {
  /** 一句话核心循环 */
  core_loop?: string;
  /** 卖点清单（有序，诊断的卖点映射候选只能从这里取） */
  selling_points?: string[];
  /** 必展示元素 */
  must_show?: string[];
  /** 禁止表达 */
  forbidden_claims?: string[];
  /** 合规限制 */
  compliance_limits?: string[];
  /** 成功指标口径定义 */
  success_metric_defs?: string[];
}

/** POST /settings/product-facts/import 返回：产品资料文件的 LLM 解析结果。
 *  不落库——前端回填表单、用户检查后走 PUT /settings 保存。 */
export interface ProductFactsImportResult {
  /** 抽取出的产品事实（固定六键，资料未覆盖的键为空值） */
  product_facts: ProductFacts;
  /** 抽取文本字符数（截断前） */
  extracted_chars: number;
  /** 资料过长，抽取文本被截断 */
  truncated: boolean;
}

/** 诊断受众上下文（全可选 string；全空按未提供处理）。 */
export interface LabAudience {
  gender?: string;
  age?: string;
  region?: string;
  category?: string;
}

/** POST /lab/diagnoses body. */
export interface CreateDiagnosisRequest {
  asset_id: string;
  audience?: LabAudience;
  /** 报告输出语言；缺省时前端注入当前界面语言（后端兜底 zh）。 */
  lang?: "zh" | "en";
  /** false（默认）：幂等/翻译分流；true：忽略缓存全量重跑。 */
  force_regenerate?: boolean;
}

/** 观察层（analysis_results 字段照实装配；分析未就绪时整体为 null）。 */
export interface LabObservation {
  summary: string | null;
  hook: string | null;
  conflict: string | null;
  gameplay: string | null;
  reward: string | null;
  characters: string[] | null;
  environment: string[] | null;
  emotion: string[] | null;
  tags: string[] | null;
  variant_factors: string[] | null;
  creative_name: string | null;
}

/** 词表缺口候选：AI 判不出受控词表枚举值时提名的新词。
 *  诊断 output 内嵌为本次素材的候选；/lab/vocab-gaps 聚合为跨素材复现视图。 */
export interface LabVocabGap {
  /** 所属受控词表字段（词表组名，如 hook_mechanism / form_tag） */
  field: string;
  /** AI 提名的新词 id */
  proposal: string;
  /** 提名理由 */
  rationale: string;
}

/** GET /lab/vocab-gaps 单条：跨素材聚合的缺口候选（count 降序）。 */
export interface LabVocabGapItem extends LabVocabGap {
  /** 提名该候选的素材数 */
  count: number;
  /** 最近出现的素材（前端链到素材详情） */
  recent_assets: Array<{ asset_id: string; filename: string }>;
}

/** GET /lab/vocab-gaps payload。 */
export interface LabVocabGapsResponse {
  items: LabVocabGapItem[];
  /** 复现素材数达到该值的候选标记「建议准入」（前端徽标警示色 + 标记） */
  suggest_threshold: number;
}

/** GET /lab/references 单条：已上传竞品参考（AssetListItem 字段）
 *  + 诊断报告语言状态；列表按 created_at 倒序。 */
export interface LabReferenceItem extends AssetListItem {
  /** 当前 prompt 版本已有的报告语言（如 ["zh"]）；非空 = 可直接打开报告 */
  diagnosis_current_langs: string[];
  /** 旧版本（stale）报告语言——词表/prompt 升级前的存量报告 */
  diagnosis_stale_langs: string[];
}

/** GET /lab/references payload。 */
export interface LabReferenceListOut {
  items: LabReferenceItem[];
}

/** 六要素定性诊断输出（结构以后端 lab_prompts.DIAGNOSIS_SCHEMA 为准；
 *  枚举字段为受控词表 id，前端 lab.enum.* 映射展示名）。 */
export interface LabDiagnosisOutput {
  /** 一句话结论：这条素材是什么、可迁移的核心是什么 */
  verdict: string;
  classification: {
    /** 母题一句话「X 被 Y 阻断，用 Z 解决」；说不清为 unclear */
    motif: string;
    hook_mechanism: string;
    hook_reason?: string;
    form_tags: string[];
    timeliness: string;
    opening_3s_solution: string;
    /** 3 秒内是否完成关系说明 */
    opening_3s_relation_ok?: boolean;
    brand_implant_level: string;
  };
  structure: {
    segments: Array<{ kind: string; start_s: number; end_s: number; summary: string }>;
    ab_bridge_mode: string;
    b_grammar_narrative?: string[];
    b_grammar_ui?: string[];
    visual_route?: string;
    conflict_trigger: string;
  };
  content: {
    setting: string;
    characters?: string;
    key_visuals: string[];
    choice_chain?: Array<{ beat: string; choice: string; feedback: string }>;
    strong_feedback_points?: string[];
  };
  emotion: {
    primary_entry: string;
    secondary_entry?: string | null;
    threat_ladder?: string | null;
    /** 一句话情绪轨迹：哪里心疼/哪里爽 */
    emotion_curve: string;
  };
  transferable_structure: {
    /** 转化结构固定项（母题/骨架/桥接/情绪机制） */
    fixed: string[];
    /** 可换表皮项（场景/角色/美术/题材） */
    reskinnable: string[];
    /** 禁止迁移项（合规与留存生命线） */
    do_not_copy: string[];
  };
  selling_point_candidates: {
    /** 只能取自 product-facts 卖点清单 */
    mappable_points: string[];
    spectrum_layer: string;
    mapping_gaps?: string[];
    /** product-facts 缺失项清单（缺失时列这里，不编造） */
    missing_product_facts?: string[];
  };
  evidence_label: string;
  uncertainties: string[];
  /** 词表缺口候选：本次诊断中 AI 判不出枚举值时提名的新词（可选，后端聚合进 /lab/vocab-gaps） */
  vocab_gaps?: LabVocabGap[];
}

/** 落库的定性诊断（GET /lab/analysis 内嵌 + POST /lab/diagnoses 返回）。 */
export interface LabDiagnosis {
  asset_id: string;
  output: LabDiagnosisOutput;
  /** 证据分级：performance_supported / graph_supported / reference_only */
  evidence_label: string;
  prompt_version: string;
  engine_version: string;
  /** 报告输出语言（"zh"/"en"）；存量旧行可能缺该字段，前端按 "zh" 兜底 */
  lang: string;
  created_at: string;
}

/** 图证据：库内相似素材计数；无 embedding 或无候选时为 null（降级展示）。 */
export interface LabGraphEvidence {
  similar_count: number;
  threshold: number;
}

/** GET /lab/analysis/{asset_id} payload：观察层 + 当前诊断 + 证据只读视图。 */
export interface LabAnalysisResponse {
  asset_id: string;
  analysis_status: AnalysisStatus;
  observation: LabObservation | null;
  /** 当前 prompt 版本的诊断；未诊断为 null */
  diagnosis: LabDiagnosis | null;
  /** 存在旧版本诊断（词表/prompt 已升级，可重新诊断） */
  diagnosis_stale: boolean;
  /** 另一语言已有当前版本报告——本次诊断可走翻译路径（约 30 秒），否则全量生成 1–3 分钟 */
  other_lang_available: boolean;
  graph_evidence: LabGraphEvidence | null;
  product_facts: ProductFacts;
}

// ---------------------------------------------------------------------------
// Settings (§3)
// ---------------------------------------------------------------------------

export interface SettingsResponse {
  api_key_set: boolean;
  api_key_masked: string;
  base_url: string;
  vision_model: string;
  embedding_model: string;
  /** embedding 后端三态：off=关闭 / provider=服务商端点 / local=本地模型（默认，shadow 只写入） */
  embedding_backend: EmbeddingBackend;
  /** 当前生效的 embedding 模型 id（只读；切换时存量向量自动失效清空） */
  embedding_model_active: string;
  /** 判定采样温度（0–1，默认 0.7；自洽投票依赖采样随机性） */
  judge_temperature: number;
  telemetry_enabled: boolean;
  telemetry_instance_id: string;
  /** 合并自动执行开关（默认开；LLM 3/3 + pHash 对齐 ≥0.90 才自动合并） */
  merge_auto_enabled: boolean;
  /** 观察对自动结案（默认关闭；需独立判例认证） */
  observation_auto_close_enabled: boolean;
  /** 显示指标（顺序即展示顺序）；见 services/settings.DISPLAY_METRICS */
  metric_profile: string[];
  /** 参与 KEEP/ITERATE/PAUSE 判定的指标 */
  judge_metrics: string[];
  /** 判定阈值（cpp_red_line / roas_green_line 等，roas 与留存为比率） */
  metric_thresholds: Record<string, number>;
  /** 分市场阈值覆盖（市场标签 → 阈值键 → 值；空 = 跟随全局/品类档） */
  market_thresholds: Record<string, Record<string, number>>;
  /** 项目品类（"" = 未设置，触发首启引导） */
  project_category: string;
  /** 文件名市场前缀（见 services/markets） */
  market_prefixes: string[];
  /** 规范市场码表（码 → 展示名；Settings 页预置分市场阈值行用） */
  market_codes: Record<string, string>;
  /** 创意评分四要素权重（performance/freshness/evolution/confidence） */
  score_weights: Record<string, number>;
  /** 建议归档阈值：评分低于它且闲置超期 → 进收件箱 */
  archive_score_threshold: number;
  archive_idle_days: number;
  /** 生命周期自动流转总开关（active→watch 自动标记） */
  lifecycle_auto_enabled: boolean;
  /** 产品事实（Creative Lab M1 诊断 prompt 注入用；{} = 未配置） */
  product_facts?: ProductFacts;
}

/** embedding 后端三态（services/embedding.EMBEDDING_BACKENDS） */
export type EmbeddingBackend = "off" | "provider" | "local";

export interface UpdateSettingsRequest {
  api_key?: string;
  base_url?: string;
  vision_model?: string;
  embedding_model?: string;
  embedding_backend?: EmbeddingBackend;
  judge_temperature?: number;
  telemetry_enabled?: boolean;
  merge_auto_enabled?: boolean;
  observation_auto_close_enabled?: boolean;
  metric_profile?: string[];
  judge_metrics?: string[];
  metric_thresholds?: Record<string, number>;
  market_thresholds?: Record<string, Record<string, number>>;
  project_category?: string;
  score_weights?: Record<string, number>;
  archive_score_threshold?: number;
  archive_idle_days?: number;
  lifecycle_auto_enabled?: boolean;
  market_prefixes?: string[];
  /** 产品事实（Creative Lab M1）；空 list 提交空数组，缺键不动旧值 */
  product_facts?: ProductFacts;
}

/** GET /settings/ai/models：端点可用模型 id 列表 */
export interface AiModelsInfo {
  models: string[];
}

/** POST /settings/ai/test：连接测试结果（ok=false 时 message 是人话原因） */
export interface AiTestResult {
  ok: boolean;
  /** legacy 中文兜底文案；前端优先按 code + params 渲染 */
  message: string;
  /** i18n 码（settings.aiTest.* / error.* 模板）；空串 = 无码直接显示 message */
  code?: string;
  params?: Record<string, number | string>;
}

// ---------------------------------------------------------------------------
// Request bodies (§3)
// ---------------------------------------------------------------------------

/** PUT /assets/{id} — editable analysis fields + creative_name. */
export type UpdateAssetRequest = Partial<AnalysisResult>;

/** POST /analysis. */
export interface RunAnalysisRequest {
  asset_id: string;
}

/** POST /graph/merge. */
export interface MergeRequest {
  source_creative_id: string;
  target_creative_id: string;
  /** block 级守卫命中（推翻既定"维持拆分"裁决）时必填的理由 */
  force_reason?: string;
}

/** POST /graph/split. */
export interface SplitRequest {
  creative_id: string;
  variant_ids: string[];
}

/** GET /graph/auto-merges 单条审计记录（支持一键拆分撤销）。 */
export interface AutoMergeRecord {
  id: string;
  kind: "merge" | "cluster";
  target_creative_id: string | null;
  target_creative_name: string;
  source_creative_name: string;
  moved_variant_count: number;
  evidence: string;
  created_at: string;
  undone_at: string | null;
  undone_creative_id: string | null;
  undo_reason: string;
  can_undo: boolean;
}

/** GET /graph/auto-merges payload。 */
export interface AutoMergeListResponse {
  items: AutoMergeRecord[];
  total_active: number;
  total_variants_merged: number;
  target_creative_count: number;
}

/** POST /graph/auto-merges/{id}/undo payload。 */
export interface AutoMergeUndoResponse {
  record: AutoMergeRecord;
  restored_creative_id: string;
  restored_creative_name: string;
}

/** POST /upload response — the created assets. */
export interface SkippedFile {
  filename: string;
  /** legacy 中文兜底文案；前端优先按 code 渲染 */
  reason: string;
  /** i18n 码（upload.skip.<code 去掉 upload_ 前缀> 模板） */
  code?: string | null;
}

/** Excel 窗口重叠警告：code + params 供前端 i18n，message 为中文兜底。 */
export interface UploadWarning {
  code: string;
  message: string;
  params: Record<string, number | string | string[] | null>;
}

export interface UploadResult {
  uploaded: AssetListItem[];
  skipped: SkippedFile[];
  warnings: UploadWarning[];
}

export type UploadResponse = UploadResult;
