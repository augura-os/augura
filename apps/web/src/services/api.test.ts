import { beforeEach, describe, expect, it, vi } from "vitest";
import type { LabDiagnosis } from "@shared";

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));

vi.mock("../services/client", () => ({
  apiClient: { get: mocks.get, post: mocks.post },
}));

import { setLang } from "../lib/i18n";
import {
  createLabDiagnosis,
  fetchAutoMerges,
  fetchObservations,
  getLabAnalysis,
  mergeCreativesBulk,
  testAiConnection,
  undoAutoMerge,
} from "./api";

function okEnvelope(data: Partial<LabDiagnosis> = {}) {
  return {
    data: {
      success: true,
      message: "",
      data: { asset_id: "asset-1", lang: "zh", ...data },
    },
  };
}

describe("createLabDiagnosis", () => {
  beforeEach(() => {
    mocks.post.mockReset();
    mocks.post.mockResolvedValue(okEnvelope());
    setLang("en");
  });

  it("injects the current UI language into the request body", async () => {
    setLang("zh");
    await createLabDiagnosis({ asset_id: "asset-1" });
    expect(mocks.post).toHaveBeenCalledWith(
      "/lab/diagnoses",
      { asset_id: "asset-1", lang: "zh", force_regenerate: false },
      { timeout: 600000 },
    );
  });

  it("follows the UI language when it is English", async () => {
    await createLabDiagnosis({ asset_id: "asset-1" });
    expect(mocks.post).toHaveBeenCalledWith(
      "/lab/diagnoses",
      { asset_id: "asset-1", lang: "en", force_regenerate: false },
      { timeout: 600000 },
    );
  });

  it("respects an explicit lang passed by the caller", async () => {
    setLang("zh");
    await createLabDiagnosis({ asset_id: "asset-1", lang: "en" });
    expect(mocks.post).toHaveBeenCalledWith(
      "/lab/diagnoses",
      { asset_id: "asset-1", lang: "en", force_regenerate: false },
      { timeout: 600000 },
    );
  });

  it("keeps the audience field alongside the injected lang", async () => {
    await createLabDiagnosis({ asset_id: "asset-1", audience: { gender: "male" } });
    expect(mocks.post).toHaveBeenCalledWith(
      "/lab/diagnoses",
      { asset_id: "asset-1", audience: { gender: "male" }, lang: "en", force_regenerate: false },
      { timeout: 600000 },
    );
  });

  it("passes force_regenerate through when the caller asks for a full rerun", async () => {
    await createLabDiagnosis({ asset_id: "asset-1", force_regenerate: true });
    expect(mocks.post).toHaveBeenCalledWith(
      "/lab/diagnoses",
      { asset_id: "asset-1", lang: "en", force_regenerate: true },
      { timeout: 600000 },
    );
  });
});

describe("getLabAnalysis", () => {
  beforeEach(() => {
    mocks.get.mockReset();
    mocks.get.mockResolvedValue({
      data: { success: true, message: "", data: { analysis_status: "completed" } },
    });
  });

  it("passes lang as a query param so the diagnosis matches the UI language", async () => {
    await getLabAnalysis("asset-1", "en");
    expect(mocks.get).toHaveBeenCalledWith("/lab/analysis/asset-1", { params: { lang: "en" } });

    await getLabAnalysis("asset-1", "zh");
    expect(mocks.get).toHaveBeenCalledWith("/lab/analysis/asset-1", { params: { lang: "zh" } });
  });
});

describe("fetchObservations", () => {
  beforeEach(() => {
    mocks.get.mockReset();
    mocks.get.mockResolvedValue({
      data: { success: true, message: "", data: { items: [], total: 121 } },
    });
  });

  it("requests only observing pairs with the requested page offset", async () => {
    await expect(fetchObservations(50, 100)).resolves.toEqual({ items: [], total: 121 });
    expect(mocks.get).toHaveBeenCalledWith("/review/observations", {
      params: { status: "observing", limit: 50, offset: 100 },
    });
  });
});

describe("auto-merge audit API", () => {
  beforeEach(() => {
    mocks.get.mockReset();
    mocks.post.mockReset();
  });

  it("fetches recent auto-merge records with query params", async () => {
    const payload = {
      items: [],
      total_active: 0,
      total_variants_merged: 0,
      target_creative_count: 0,
    };
    mocks.get.mockResolvedValue({ data: { success: true, message: "", data: payload } });
    await expect(fetchAutoMerges(72, true)).resolves.toEqual(payload);
    expect(mocks.get).toHaveBeenCalledWith("/graph/auto-merges", {
      params: { hours: 72, include_undone: true },
    });
  });

  it("posts undo request with reason", async () => {
    const payload = {
      record: { id: "rec-1" },
      restored_creative_id: "c-restored",
      restored_creative_name: "orig-name",
    };
    mocks.post.mockResolvedValue({ data: { success: true, message: "", data: payload } });
    await expect(undoAutoMerge("rec-1", "different loop")).resolves.toEqual(payload);
    expect(mocks.post).toHaveBeenCalledWith("/graph/auto-merges/rec-1/undo", {
      reason: "different loop",
    });
  });

  it("posts bulk merge with idempotency header", async () => {
    const payload = { results: [], summary: { success: 0, skipped: 0, failed: 0 } };
    mocks.post.mockResolvedValue({ data: { success: true, message: "", data: payload } });
    await expect(
      mergeCreativesBulk(
        [{ source_creative_id: "c-2", target_creative_id: "c-1" }],
        "idem-1",
      ),
    ).resolves.toEqual(payload);
    expect(mocks.post).toHaveBeenCalledWith(
      "/graph/merge/bulk",
      { pairs: [{ source_creative_id: "c-2", target_creative_id: "c-1" }] },
      { headers: { "Idempotency-Key": "idem-1" }, timeout: 300000 },
    );
  });

  it("posts draft credentials on testAiConnection without saving", async () => {
    mocks.post.mockResolvedValue({
      data: { success: true, message: "", data: { ok: true, message: "ok" } },
    });
    await testAiConnection({
      vision_model: "kimi-for-coding",
      base_url: "https://api.kimi.com/coding/v1",
      api_key: "sk-kimi-draft",
    });
    expect(mocks.post).toHaveBeenCalledWith("/settings/ai/test", {
      vision_model: "kimi-for-coding",
      base_url: "https://api.kimi.com/coding/v1",
      api_key: "sk-kimi-draft",
    });
  });
});
