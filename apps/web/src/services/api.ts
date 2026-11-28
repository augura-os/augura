import type { AxiosResponse } from "axios";
import type {
  AiModelsInfo,
  AiTestResult,
  AnalysisResult,
  ApiResponse,
  AssetDetail,
  AssetListItem,
  AutoMergeListResponse,
  AutoMergeUndoResponse,
  CreateDiagnosisRequest,
  Derivation,
  DerivationFactor,
  DerivationVerdict,
  DnaFamily,
  EvolutionChain,
  GraphResponse,
  LabAnalysisResponse,
  LabDiagnosis,
  LabReferenceListOut,
  LabVocabGapsResponse,
  MergeRequest,
  ObservationPage,
  PerformanceRecord,
  ProductFactsImportResult,
  RecommendationReport,
  ReviewQueue,
  RunAnalysisRequest,
  SettingsResponse,
  SplitRequest,
  UpdateAssetRequest,
  UpdateSettingsRequest,
  UploadResponse,
} from "@shared";
import { apiClient } from "./client";
import { getLang, type Lang } from "../lib/i18n";

/** Unwrap the { success, data, message } envelope; throws a readable Error on failure. */
async function unwrap<T>(promise: Promise<AxiosResponse<ApiResponse<T>>>): Promise<T> {
  const res = await promise;
  if (!res.data.success) {
    throw new Error(res.data.message || "Request failed");
  }
  return res.data.data as T;
}

// --- Graph -----------------------------------------------------------------

export function fetchGraph(): Promise<GraphResponse> {
  return unwrap(apiClient.get<ApiResponse<GraphResponse>>("/graph"));
}

/** Creative ids created within `hours` (graph NEW badge). */
export function fetchRecentCreativeIds(hours = 48): Promise<string[]> {
  return unwrap(
    apiClient.get<ApiResponse<string[]>>("/creatives/recent-ids", {
      params: { hours },
    }),
  );
}

export function mergeCreatives(body: MergeRequest): Promise<unknown> {
  return unwrap(apiClient.post<ApiResponse<unknown>>("/graph/merge", body));
}

export function linkSimilar(body: {
  source_creative_id: string;
  target_creative_id: string;
  reason?: string;
}): Promise<unknown> {
  return unwrap(apiClient.post<ApiResponse<unknown>>("/graph/similar", body));
}

export function splitCreative(body: SplitRequest): Promise<unknown> {
  return unwrap(apiClient.post<ApiResponse<unknown>>("/graph/split", body));
}

export function fetchAutoMerges(
  hours = 72,
  includeUndone = false,
): Promise<AutoMergeListResponse> {
  return unwrap(
    apiClient.get<ApiResponse<AutoMergeListResponse>>("/graph/auto-merges", {
      params: { hours, include_undone: includeUndone },
    }),
  );
}

export function undoAutoMerge(
  recordId: string,
  reason = "",
): Promise<AutoMergeUndoResponse> {
  return unwrap(
    apiClient.post<ApiResponse<AutoMergeUndoResponse>>(
      `/graph/auto-merges/${recordId}/undo`,
      { reason },
    ),
  );
}

// --- Creatives ---------------------------------------------------------------

export function fetchCreativePerformance(creativeId: string): Promise<PerformanceRecord[]> {
  return unwrap(
    apiClient.get<ApiResponse<PerformanceRecord[]>>(`/creatives/${creativeId}/performance`),
  );
}

export function fetchRecommendations(): Promise<RecommendationReport> {
  return unwrap(apiClient.get<ApiResponse<RecommendationReport>>("/creatives/recommendations"));
}

/** POST /creatives/recommendations/refresh — 有状态刷新：重算 creative score
 *  并自动流转 lifecycle_state（active→watch），返回流转统计。
 *  GET 已纯读化，看板拉取前先 fire 一次保持"打开即见最新 watch 状态"。 */
export function refreshRecommendations(): Promise<{ transitions: number }> {
  return unwrap(
    apiClient.post<ApiResponse<{ transitions: number }>>(
      "/creatives/recommendations/refresh",
    ),
  );
}

export function fetchReviewQueue(): Promise<ReviewQueue> {
  // merge_limit=100：候选确定性排序，不带上限只出前 20 对（第 21 对永不可见）。
  // 后端未支持该参数时忽略查询串，行为同旧版。
  return unwrap(
    apiClient.get<ApiResponse<ReviewQueue>>("/review/queue", {
      params: { merge_limit: 100 },
    }),
  );
}

export function fetchObservations(limit = 50, offset = 0): Promise<ObservationPage> {
  return unwrap(
    apiClient.get<ApiResponse<ObservationPage>>("/review/observations", {
      params: { status: "observing", limit, offset },
    }),
  );
}

export function fetchEvolution(creativeId: string): Promise<EvolutionChain> {
  return unwrap(apiClient.get<ApiResponse<EvolutionChain>>(`/creatives/${creativeId}/evolution`));
}

export function updateDerivation(
  derivationId: string,
  body: Partial<{ factor: DerivationFactor; verdict: DerivationVerdict; note: string }>,
): Promise<Derivation> {
  return unwrap(apiClient.put<ApiResponse<Derivation>>(`/derivations/${derivationId}`, body));
}

/** DELETE /derivations/{id} — 解链（确认误链后移除 DERIVED_FROM 边）。 */
export function deleteDerivation(derivationId: string): Promise<null> {
  return unwrap(apiClient.delete<ApiResponse<null>>(`/derivations/${derivationId}`));
}

export function fetchDnas(): Promise<DnaFamily[]> {
  return unwrap(apiClient.get<ApiResponse<DnaFamily[]>>("/dnas"));
}

/** POST /dnas — 手动创建 DNA 家族（code 由后端发号）。 */
export function createDna(body: {
  name: string;
  hook_prototype?: string;
  core_mechanic?: string;
  narrative_structure?: string;
}): Promise<DnaFamily> {
  return unwrap(apiClient.post<ApiResponse<DnaFamily>>("/dnas", body));
}

/** POST /dnas/suggest-families — 智能建族：LLM 批量提案进收件箱，返回提案族数。 */
export function suggestFamilies(): Promise<number> {
  // Bootstrap clusters all unassigned creatives and drafts one family per
  // cluster via LLM — synchronous and slow on larger libraries, so allow a
  // long wait like upload (default 60s aborts mid-run with a false failure).
  return unwrap(
    apiClient.post<ApiResponse<number>>("/dnas/suggest-families", null, { timeout: 300000 }),
  );
}

/** POST /dnas/confirm-family — 确认一个智能建族提案（允许改名后确认；
 *  带 existing_dna_code 时并入已有家族，不建族只挂接，name 传 ""）。 */
export function confirmFamily(body: {
  suggestion_id: string;
  name: string;
  hook_prototype?: string;
  core_mechanic?: string;
  narrative_structure?: string;
  keywords?: string[];
  member_ids: string[];
  existing_dna_code?: string | null;
}): Promise<DnaFamily> {
  return unwrap(apiClient.post<ApiResponse<DnaFamily>>("/dnas/confirm-family", body));
}

/** POST /dnas/dismiss-family — 跳过提案（只删建议，不建族）。 */
export function dismissFamily(suggestionId: string): Promise<null> {
  return unwrap(
    apiClient.post<ApiResponse<null>>("/dnas/dismiss-family", {
      suggestion_id: suggestionId,
    }),
  );
}

// --- 批量接口（契约 §2：per-item 结果统一结构 + Idempotency-Key 幂等） --------

export type BatchItemStatus = "success" | "skipped" | "failed";

export type BatchItemReason =
  | "empty_family"
  | "not_found"
  | "already_done"
  | "conflict"
  | "blocked"
  | "error"
  | null;

export interface BatchItemResult {
  /** 输入项 id（confirm-families 为 suggestion_id，batch-assign 为 creative_id） */
  id: string;
  status: BatchItemStatus;
  reason: BatchItemReason;
  message?: string | null;
  data?: Record<string, unknown> | null;
}

export interface BatchSummary {
  success: number;
  skipped: number;
  failed: number;
}

export interface BatchResponse {
  results: BatchItemResult[];
  summary: BatchSummary;
}

/** POST /dnas/confirm-families — 批量确认建族提案（按 AI 建议原样建族；
 *  空族护栏由后端返回 skipped(reason="empty_family")）。批量同步执行 + 末尾
 *  rebuild_mirror，放宽超时（与 suggestFamilies 同口径）。 */
export function confirmFamiliesBatch(
  suggestionIds: string[],
  idempotencyKey: string,
): Promise<BatchResponse> {
  return unwrap(
    apiClient.post<ApiResponse<BatchResponse>>(
      "/dnas/confirm-families",
      { suggestion_ids: suggestionIds },
      { headers: { "Idempotency-Key": idempotencyKey }, timeout: 300000 },
    ),
  );
}

export function confirmRuleKeyword(suggestionId: string): Promise<null> {
  return unwrap(
    apiClient.post<ApiResponse<null>>("/dnas/rule-keywords/confirm", {
      suggestion_id: suggestionId,
    }),
  );
}

export function dismissRuleKeyword(suggestionId: string): Promise<null> {
  return unwrap(
    apiClient.post<ApiResponse<null>>("/dnas/rule-keywords/dismiss", {
      suggestion_id: suggestionId,
    }),
  );
}

export function assignCreativeDna(
  creativeId: string,
  dnaId: string | null,
): Promise<DnaFamily | null> {
  return unwrap(
    apiClient.put<ApiResponse<DnaFamily | null>>(`/creatives/${creativeId}/dna`, {
      dna_id: dnaId,
    }),
  );
}

/** POST /creatives/batch-assign-dna — 批量归入同一族（已在该族的项 skipped；
 *  不存在的项 failed）。批量同步执行 + 末尾 rebuild_mirror，放宽超时。 */
export function batchAssignDna(
  creativeIds: string[],
  dnaId: string,
  idempotencyKey: string,
): Promise<BatchResponse> {
  return unwrap(
    apiClient.post<ApiResponse<BatchResponse>>(
      "/creatives/batch-assign-dna",
      { creative_ids: creativeIds, dna_id: dnaId },
      { headers: { "Idempotency-Key": idempotencyKey }, timeout: 300000 },
    ),
  );
}

export function closeSimilarPair(body: {
  source_creative_id: string;
  target_creative_id: string;
  reason?: string;
}): Promise<unknown> {
  return unwrap(apiClient.post<ApiResponse<unknown>>("/graph/similar/close", body));
}

/** POST /graph/similar/bulk — 批量否决合并候选（登记观察对：不写裁决、
 *  不删数据、不阻塞未来合并，可安全批量）。per-item id 为
 *  "<creative_id>:<related_creative_id>"；已是观察对的项
 *  skipped(reason="already_done")，已有结案裁决的项 skipped(reason="conflict")。 */
export function linkSimilarBulk(
  pairs: Array<{ creative_id: string; related_creative_id: string }>,
  idempotencyKey: string,
): Promise<BatchResponse> {
  return unwrap(
    apiClient.post<ApiResponse<BatchResponse>>(
      "/graph/similar/bulk",
      { pairs },
      { headers: { "Idempotency-Key": idempotencyKey }, timeout: 300000 },
    ),
  );
}

/** POST /graph/merge/bulk — 批量合并创意（source_creative_id 并入 target_creative_id）。 */
export function mergeCreativesBulk(
  pairs: Array<{ source_creative_id: string; target_creative_id: string }>,
  idempotencyKey: string,
): Promise<BatchResponse> {
  return unwrap(
    apiClient.post<ApiResponse<BatchResponse>>(
      "/graph/merge/bulk",
      { pairs },
      { headers: { "Idempotency-Key": idempotencyKey }, timeout: 300000 },
    ),
  );
}

// --- Assets ----------------------------------------------------------------

export function fetchAssets(search?: string): Promise<AssetListItem[]> {
  return unwrap(
    apiClient.get<ApiResponse<AssetListItem[]>>("/assets", {
      params: search ? { search } : {},
    }),
  );
}

export function fetchAssetDetail(id: string): Promise<AssetDetail> {
  return unwrap(apiClient.get<ApiResponse<AssetDetail>>(`/assets/${id}`));
}

export function updateAsset(id: string, body: UpdateAssetRequest): Promise<AssetDetail> {
  return unwrap(apiClient.put<ApiResponse<AssetDetail>>(`/assets/${id}`, body));
}

/** DELETE /assets/{id} — 永久删除素材及其分析结果、图谱节点与文件（不可恢复）。 */
export function deleteAsset(assetId: string): Promise<null> {
  return unwrap(apiClient.delete<ApiResponse<null>>(`/assets/${assetId}`));
}

// --- Analysis ----------------------------------------------------------------

export function runAnalysis(assetId: string): Promise<AnalysisResult> {
  const body: RunAnalysisRequest = { asset_id: assetId };
  // Analysis runs synchronously and calls the vision model — allow a long wait.
  return unwrap(apiClient.post<ApiResponse<AnalysisResult>>("/analysis", body, { timeout: 180000 }));
}

/** POST /jobs/{assetId}/retry — 把 failed/dead 的分析任务重新排队（worker 自动重跑）。 */
export function retryAnalysisJob(assetId: string): Promise<{ id: string; asset_id: string; status: string }> {
  return unwrap(
    apiClient.post<ApiResponse<{ id: string; asset_id: string; status: string }>>(
      `/jobs/${assetId}/retry`,
    ),
  );
}

// --- Settings ----------------------------------------------------------------

export function fetchSettings(): Promise<SettingsResponse> {
  return unwrap(apiClient.get<ApiResponse<SettingsResponse>>("/settings"));
}

export function updateSettings(body: UpdateSettingsRequest): Promise<SettingsResponse> {
  return unwrap(apiClient.put<ApiResponse<SettingsResponse>>("/settings", body));
}

/** 模型自动发现：拉端点 /models 的模型 id 列表（失败时 Error.message 是人话原因）。 */
export function fetchAiModels(): Promise<string[]> {
  return unwrap(apiClient.get<ApiResponse<AiModelsInfo>>("/settings/ai/models")).then(
    (data) => data.models,
  );
}

/** 连接测试：验证表单草稿或已保存的 key+URL；带 visionModel 时验证它在模型列表中。 */
export function testAiConnection(
  input?:
    | string
    | {
        vision_model?: string;
        base_url?: string;
        api_key?: string;
      },
): Promise<AiTestResult> {
  const payload =
    typeof input === "string"
      ? { vision_model: input || null }
      : {
          vision_model: input?.vision_model || null,
          base_url: input?.base_url || null,
          api_key: input?.api_key || null,
        };
  return unwrap(apiClient.post<ApiResponse<AiTestResult>>("/settings/ai/test", payload));
}

/** POST /settings/product-facts/import — 上传产品资料文件（md/txt/docx/pdf），
 *  LLM 解析为 product_facts。不落库：返回结果回填表单，用户检查后走 PUT 保存。
 *  LLM 解析同步执行，放宽超时（与 runAnalysis 同口径）。 */
export function importProductFacts(file: File): Promise<ProductFactsImportResult> {
  const form = new FormData();
  form.append("file", file);
  return unwrap(
    apiClient.post<ApiResponse<ProductFactsImportResult>>(
      "/settings/product-facts/import",
      form,
      {
        headers: { "Content-Type": "multipart/form-data" },
        timeout: 180000,
      },
    ),
  );
}

// --- Upload ------------------------------------------------------------------

export function uploadFile(
  file: File,
  onProgress?: (percent: number) => void,
): Promise<UploadResponse> {
  const form = new FormData();
  form.append("files", file);
  return unwrap(
    apiClient.post<ApiResponse<UploadResponse>>("/upload", form, {
      headers: { "Content-Type": "multipart/form-data" },
      timeout: 300000,
      onUploadProgress: (event) => {
        if (onProgress && event.total && event.total > 0) {
          onProgress(Math.min(100, Math.round((event.loaded / event.total) * 100)));
        }
      },
    }),
  );
}

/** PUT /creatives/{id}/lifecycle — 确认归档 / 保留观察 / 恢复。 */
export function updateLifecycle(
  creativeId: string,
  body: { state: "active" | "watch" | "archived"; reason?: string },
): Promise<{ creative_id: string; lifecycle_state: string }> {
  return unwrap(
    apiClient.put<ApiResponse<{ creative_id: string; lifecycle_state: string }>>(
      `/creatives/${creativeId}/lifecycle`,
      body,
    ),
  );
}

// --- Creative Lab (M1) -------------------------------------------------------

/** POST /lab/references — 竞品参考上传（与 /upload 同一 ingest；
 *  新建 asset 自动打 competitor-reference 标签并进分析队列）。 */
export function uploadLabReference(
  file: File,
  onProgress?: (percent: number) => void,
): Promise<UploadResponse> {
  const form = new FormData();
  form.append("files", file);
  return unwrap(
    apiClient.post<ApiResponse<UploadResponse>>("/lab/references", form, {
      headers: { "Content-Type": "multipart/form-data" },
      timeout: 300000,
      onUploadProgress: (event) => {
        if (onProgress && event.total && event.total > 0) {
          onProgress(Math.min(100, Math.round((event.loaded / event.total) * 100)));
        }
      },
    }),
  );
}

/** GET /lab/references — 已上传竞品参考列表（created_at 倒序），
 *  每项带当前/旧版本报告语言清单；参考步「已分析参考」历史列表用。 */
export function getLabReferences(): Promise<LabReferenceListOut> {
  return unwrap(apiClient.get<ApiResponse<LabReferenceListOut>>("/lab/references"));
}

/** GET /lab/analysis/{assetId}?lang= — 观察层 + 当前诊断 + 证据只读视图（轮询用）。
 *  诊断按 (asset, prompt_version, lang) 存储：该语言无行时 diagnosis=null。 */
export function getLabAnalysis(assetId: string, lang: Lang): Promise<LabAnalysisResponse> {
  return unwrap(
    apiClient.get<ApiResponse<LabAnalysisResponse>>(`/lab/analysis/${assetId}`, {
      params: { lang },
    }),
  );
}

/** POST /lab/diagnoses — 同步跑定性诊断（推理型端点常态 1–3 分钟，重试场景翻倍），
 *  超时与 nginx proxy_read_timeout（600s）对齐。
 *  报告语言默认跟随界面语言；调用方显式传 lang 时以调用方为准。 */
export function createLabDiagnosis(body: CreateDiagnosisRequest): Promise<LabDiagnosis> {
  const payload: CreateDiagnosisRequest = { lang: getLang(), force_regenerate: false, ...body };
  return unwrap(
    apiClient.post<ApiResponse<LabDiagnosis>>("/lab/diagnoses", payload, { timeout: 600000 }),
  );
}

/** GET /lab/vocab-gaps — 跨素材聚合的词表缺口候选（count 降序；
 *  count ≥ suggest_threshold 的候选前端标记「建议准入」）。 */
export function getLabVocabGaps(): Promise<LabVocabGapsResponse> {
  return unwrap(apiClient.get<ApiResponse<LabVocabGapsResponse>>("/lab/vocab-gaps"));
}
